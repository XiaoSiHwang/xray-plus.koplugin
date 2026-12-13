--[[
    xray_wiki_chunker.lua
    Adaptive semantic text chunker for the LLM-Wiki analysis pipeline.
    - Respects TOC chapter boundaries and Anthology story boundaries.
    - Merges short consecutive chapters into balanced chunks to reduce API calls.
    - Losslessly splits oversized chapters and TOC-less books on paragraph/sentence
      boundaries (never truncating text at a hard byte cutoff).
    - Preserves accurate chapter/page coordinates and inter-chunk overlap context.
--]]

local plugin_path = ((...) or ""):match("(.-)[^%.]+$") or ""
local utils = require(plugin_path .. "xray_utils")

local M = {}

M.DEFAULT_TARGET_CHARS = 16000
M.DEFAULT_MIN_CHARS = 8000
M.DEFAULT_MAX_CHARS = 22000
M.DEFAULT_OVERLAP_CHARS = 400
M.DEFAULT_FALLBACK_PAGES_PER_CHUNK = 18

-- Estimate UTF-8 byte multiplier (1.0 for ASCII/Latin, up to ~2.8-3.0 for CJK)
-- so Chinese/Japanese/Korean books are chunked by logical characters (~16k chars ≈ 48KB)
-- rather than raw bytes (which previously split CJK books into 3x too many tiny chunks).
function M.estimateByteMultiplier(units)
    local sample_bytes = 0
    local non_ascii = 0
    for _, u in ipairs(units or {}) do
        local t = u.text
        if type(t) == "string" and #t > 0 then
            local limit = math.min(#t, 4096)
            for i = 1, limit do
                local b = t:byte(i)
                sample_bytes = sample_bytes + 1
                if b >= 128 then non_ascii = non_ascii + 1 end
            end
            if sample_bytes >= 8192 then break end
        end
    end
    if sample_bytes == 0 then return 1.0 end
    local ratio = non_ascii / sample_bytes
    -- Pure 3-byte CJK has ratio ~0.85..0.95 -> multiplier ~2.7..2.9
    return 1.0 + math.min(2.0, ratio * 2.1)
end

-- UTF-8 safe tail/head boundary helpers
local function isUtf8Continuation(byte)
    return byte ~= nil and byte >= 128 and byte <= 191
end

-- Snap byte index backward so it lands on a valid UTF-8 codepoint boundary
local function snapUtf8Back(s, idx)
    if not s or idx <= 0 then return 0 end
    local len = #s
    if idx >= len then return len end
    local i = idx
    while i > 0 and isUtf8Continuation(s:byte(i + 1)) do
        i = i - 1
    end
    return i
end

-- Snap byte index forward so it starts on a valid UTF-8 codepoint boundary
local function snapUtf8Forward(s, idx)
    if not s or idx <= 1 then return 1 end
    local len = #s
    if idx > len then return len + 1 end
    local i = idx
    while i <= len and isUtf8Continuation(s:byte(i)) do
        i = i + 1
    end
    return i
end

local function trimText(s)
    if type(s) ~= "string" then return "" end
    return s:match("^%s*(.-)%s*$") or ""
end

-- Find a clean split point within [min_idx, max_idx] preferring paragraph breaks,
-- then line breaks, then CJK/Latin sentence endings, then whitespace.
local function findSemanticSplitPoint(text, start_idx, max_end)
    local len = #text
    if max_end >= len then return len end

    local window_start = math.max(start_idx, math.floor(start_idx + (max_end - start_idx) * 0.55))
    local slice = text:sub(window_start, max_end)

    -- 1. Paragraph break (\n\n)
    local last_para = nil
    local pos = 1
    while true do
        local s, e = slice:find("\n%s*\n", pos)
        if not s then break end
        last_para = e
        pos = e + 1
    end
    if last_para then
        return snapUtf8Back(text, window_start + last_para - 1)
    end

    -- 2. Single newline (\n)
    local last_nl = slice:match(".*()\n")
    if last_nl then
        return snapUtf8Back(text, window_start + last_nl - 1)
    end

    -- 3. Sentence punctuation (Chinese & Latin)
    local best_sent = nil
    for _, pat in ipairs({ "。", "！", "？", "%.%s", "!%s", "%?%s" }) do
        local p = 1
        while true do
            local s, e = slice:find(pat, p)
            if not s then break end
            if not best_sent or e > best_sent then
                best_sent = e
            end
            p = e + 1
        end
    end
    if best_sent then
        return snapUtf8Back(text, window_start + best_sent - 1)
    end

    -- 4. Whitespace boundary
    local last_sp = slice:match(".*()%s")
    if last_sp then
        return snapUtf8Back(text, window_start + last_sp - 1)
    end

    -- 5. Hard UTF-8 safe boundary
    return snapUtf8Back(text, max_end)
end

-- Extract a clean trailing overlap snippet from previous chunk text
function M.extractOverlapTail(text, overlap_chars)
    if type(text) ~= "string" or #text == 0 then return "" end
    overlap_chars = overlap_chars or M.DEFAULT_OVERLAP_CHARS
    if overlap_chars <= 0 then return "" end
    if #text <= overlap_chars then return trimText(text) end

    local raw_start = snapUtf8Forward(text, #text - overlap_chars + 1)
    local tail = text:sub(raw_start)
    -- Try to start on a clean paragraph/line boundary inside the first half of tail
    local nl = tail:find("\n")
    if nl and nl < math.floor(#tail * 0.5) then
        tail = tail:sub(nl + 1)
    end
    return trimText(tail)
end

-- Losslessly split a long string into semantic pieces <= max_chars.
-- Returns array of { text = string, overlap_prefix = string, ratio_start = 0..1, ratio_end = 0..1 }
function M.splitLongText(text, max_chars, overlap_chars)
    if type(text) ~= "string" then return {} end
    local cleaned = trimText(text)
    if #cleaned == 0 then return {} end

    max_chars = math.max(500, tonumber(max_chars) or M.DEFAULT_MAX_CHARS)
    overlap_chars = math.max(0, math.min(math.floor(max_chars * 0.2), tonumber(overlap_chars) or M.DEFAULT_OVERLAP_CHARS))

    local total_len = #cleaned
    if total_len <= max_chars then
        return {
            {
                text = cleaned,
                overlap_prefix = "",
                ratio_start = 0.0,
                ratio_end = 1.0,
            }
        }
    end

    local parts = {}
    local cursor = 1
    local prev_tail = ""
    local guard = 0
    while cursor <= total_len and guard < 5000 do
        guard = guard + 1
        local max_end = math.min(total_len, cursor + max_chars - 1)
        local split_end = findSemanticSplitPoint(cleaned, cursor, max_end)
        if not split_end or split_end < cursor then
            split_end = snapUtf8Back(cleaned, max_end)
            if split_end < cursor then
                split_end = math.min(total_len, snapUtf8Forward(cleaned, cursor + 1) - 1)
            end
        end

        local piece = trimText(cleaned:sub(cursor, split_end))
        if #piece > 0 then
            table.insert(parts, {
                text = piece,
                overlap_prefix = prev_tail,
                ratio_start = (cursor - 1) / total_len,
                ratio_end = split_end / total_len,
            })
            prev_tail = M.extractOverlapTail(piece, overlap_chars)
        end

        cursor = snapUtf8Forward(cleaned, split_end + 1)
        while cursor <= total_len and cleaned:sub(cursor, cursor):match("%s") do
            cursor = cursor + 1
        end
    end

    return parts
end

-- Interpolate page range for a sub-part of a chapter
local function interpolatePages(start_page, end_page, ratio_start, ratio_end)
    local sp = tonumber(start_page) or 1
    local ep = tonumber(end_page) or sp
    if ep < sp then ep = sp end
    local span = ep - sp
    local sub_start = sp + math.floor(span * (ratio_start or 0))
    local sub_end = sp + math.ceil(span * (ratio_end or 1))
    sub_start = math.max(sp, math.min(ep, sub_start))
    sub_end = math.max(sub_start, math.min(ep, sub_end))
    return sub_start, sub_end
end

-- Extract full text of a chapter without 40KB hard truncation.
-- Reads via ChapterAnalyzer/document helpers in bounded page windows to stay Kindle-RAM-friendly.
local function extractFullChapterText(ui, chapter_analyzer, chapter, next_chapter, max_page)
    if not ui or not ui.document or not chapter then return "" end
    local doc = ui.document
    local total_pages = (doc.getPageCount and doc:getPageCount()) or 1
    local sp = tonumber(chapter.page) or 1
    local ep = tonumber(chapter.end_page)
    if not ep and next_chapter and tonumber(next_chapter.page) then
        ep = math.max(sp, tonumber(next_chapter.page) - 1)
    end
    ep = ep or total_pages
    if max_page and ep > max_page then
        ep = max_page
    end
    if ep < sp then return "" end

    -- Reflowable XPointer extraction when not truncated mid-chapter by max_page
    local truncated_by_max = max_page and chapter.end_page and max_page < chapter.end_page
    if not truncated_by_max and doc.getTextFromXPointers and chapter.xpointer then
        local end_xp = next_chapter and next_chapter.xpointer
        if not end_xp and doc.getEndXPointer then
            end_xp = doc:getEndXPointer()
        end
        if end_xp then
            local ok, txt = pcall(function()
                return doc:getTextFromXPointers(chapter.xpointer, end_xp)
            end)
            if ok and type(txt) == "string" and #txt > 0 then
                return txt
            end
        end
    end

    -- Fallback: read via page range without tight 40KB cutoff
    if chapter_analyzer and chapter_analyzer.getTextFromPageRange then
        local txt = chapter_analyzer:getTextFromPageRange(ui, sp, ep, 400000)
        if type(txt) == "string" and #txt > 0 then
            return txt
        end
    end

    if chapter_analyzer and chapter_analyzer.getSingleChapterText then
        return chapter_analyzer:getSingleChapterText(ui, chapter, next_chapter, max_page, 400000) or ""
    end

    return ""
end

local function makeChunkId(idx, story_id)
    if story_id and story_id ~= "" then
        local safe_st = tostring(story_id):lower():gsub("[^%w_]", "_")
        return string.format("%s_chunk_%03d", safe_st, idx)
    end
    return string.format("chunk_%03d", idx)
end

-- Pure function: assemble adaptive chunks from a pre-extracted list of chapter units.
-- Each unit: { title, toc_index, page, end_page, text, story_id, story_title }
function M.assembleChunksFromUnits(units, opts)
    opts = opts or {}
    local mult = opts.byte_multiplier or (opts.scale_for_utf8 == false and 1.0 or M.estimateByteMultiplier(units))
    local raw_target = math.max(1000, tonumber(opts.target_chars) or M.DEFAULT_TARGET_CHARS)
    local target_chars = math.floor(raw_target * mult)
    local min_chars = math.max(500, math.floor((tonumber(opts.min_chars) or math.min(M.DEFAULT_MIN_CHARS, math.floor(raw_target * 0.55))) * mult))
    local max_chars = math.max(target_chars, math.floor((tonumber(opts.max_chars) or math.max(M.DEFAULT_MAX_CHARS, math.floor(raw_target * 1.35))) * mult))
    local overlap_chars = tonumber(opts.overlap_chars)
    if overlap_chars == nil then overlap_chars = math.floor(M.DEFAULT_OVERLAP_CHARS * mult) end

    local chunks = {}
    local buffer = nil
    local prev_tail_by_story = {}

    local function storyKey(st)
        return (st and st ~= "") and tostring(st) or "__default__"
    end

    local function flushBuffer()
        if not buffer then return end
        local combined = trimText(table.concat(buffer.text_parts, "\n\n"))
        if #combined > 0 then
            local sk = storyKey(buffer.story_id)
            local idx = #chunks + 1
            local overlap_prefix = buffer.overlap_prefix
            if overlap_prefix == nil then
                overlap_prefix = prev_tail_by_story[sk] or ""
            end
            table.insert(chunks, {
                chunk_id = makeChunkId(idx, buffer.story_id),
                index = idx,
                chapter_indices = buffer.chapter_indices,
                chapter_titles = buffer.chapter_titles,
                title = #buffer.chapter_titles == 1
                    and buffer.chapter_titles[1]
                    or (buffer.chapter_titles[1] .. " – " .. buffer.chapter_titles[#buffer.chapter_titles]),
                start_page = buffer.start_page,
                end_page = buffer.end_page,
                story_id = buffer.story_id,
                story_title = buffer.story_title,
                char_count = #combined,
                overlap_prefix = overlap_prefix,
                text = combined,
            })
            prev_tail_by_story[sk] = M.extractOverlapTail(combined, overlap_chars)
        end
        buffer = nil
    end

    for _, unit in ipairs(units or {}) do
        local txt = trimText(unit.text or "")
        if #txt >= (opts.min_unit_chars or 30) then
            local ch_idx = unit.toc_index or unit.chapter_index or 1
            local ch_title = unit.title or ("Chapter " .. tostring(ch_idx))
            local sp = tonumber(unit.page) or 1
            local ep = tonumber(unit.end_page) or sp
            if ep < sp then ep = sp end

            -- Story boundary check: never merge across Anthology stories
            if buffer and (buffer.story_id or "") ~= (unit.story_id or "") then
                flushBuffer()
            end

            if #txt > max_chars then
                -- Oversized chapter: flush current buffer first, then split losslessly
                flushBuffer()
                local sub_parts = M.splitLongText(txt, target_chars, overlap_chars)
                local sk = storyKey(unit.story_id)
                for p_i, sp_item in ipairs(sub_parts) do
                    local sub_sp, sub_ep = interpolatePages(sp, ep, sp_item.ratio_start, sp_item.ratio_end)
                    local part_title = (#sub_parts > 1)
                        and string.format("%s (%d/%d)", ch_title, p_i, #sub_parts)
                        or ch_title
                    local idx = #chunks + 1
                    local overlap_prefix = (p_i == 1) and (prev_tail_by_story[sk] or "") or (sp_item.overlap_prefix or "")
                    table.insert(chunks, {
                        chunk_id = makeChunkId(idx, unit.story_id),
                        index = idx,
                        chapter_indices = { ch_idx },
                        chapter_titles = { part_title },
                        title = part_title,
                        start_page = sub_sp,
                        end_page = sub_ep,
                        story_id = unit.story_id,
                        story_title = unit.story_title,
                        char_count = #sp_item.text,
                        overlap_prefix = overlap_prefix,
                        text = sp_item.text,
                    })
                    prev_tail_by_story[sk] = M.extractOverlapTail(sp_item.text, overlap_chars)
                end
            else
                -- Normal or short chapter: merge into buffer while within budget
                if buffer and (buffer.char_count + #txt + 2) > max_chars then
                    flushBuffer()
                end
                if not buffer then
                    buffer = {
                        chapter_indices = {},
                        chapter_titles = {},
                        text_parts = {},
                        start_page = sp,
                        end_page = ep,
                        story_id = unit.story_id,
                        story_title = unit.story_title,
                        char_count = 0,
                    }
                end
                table.insert(buffer.chapter_indices, ch_idx)
                table.insert(buffer.chapter_titles, ch_title)
                local tagged = string.format("### %s (p. %d-%d)\n%s", ch_title, sp, ep, txt)
                table.insert(buffer.text_parts, tagged)
                buffer.end_page = math.max(buffer.end_page, ep)
                buffer.char_count = buffer.char_count + #tagged + 2

                if buffer.char_count >= target_chars or (buffer.char_count >= min_chars and #buffer.chapter_indices >= 3) then
                    flushBuffer()
                end
            end
        end
    end

    flushBuffer()
    return chunks
end

-- Build adaptive semantic chunks from a KOReader UI/document instance.
-- opts:
--   target_chars, min_chars, max_chars, overlap_chars
--   chapter_analyzer, plugin (optional for Anthology / isNonNarrativeChapter)
--   target_chapters (optional subset of TOC chapters to chunk)
--   max_page (optional spoiler/reading ceiling)
--   start_page (optional lower bound)
function M.buildChunksFromDocument(ui, opts)
    opts = opts or {}
    if not ui or not ui.document then return {} end

    local doc = ui.document
    local total_pages = (doc.getPageCount and doc:getPageCount()) or 1
    local max_page = opts.max_page and math.min(total_pages, opts.max_page) or total_pages
    local start_page = math.max(1, opts.start_page or 1)
    local chapter_analyzer = opts.chapter_analyzer
    local plugin = opts.plugin

    -- Resolve TOC
    local flat_toc = nil
    if opts.target_chapters and #opts.target_chapters > 0 then
        flat_toc = opts.target_chapters
    else
        local ok_toc, raw_toc = pcall(function() return doc.getToc and doc:getToc() end)
        if ok_toc and raw_toc and #raw_toc > 0 then
            flat_toc = utils:flattenTOC(raw_toc)
        end
    end

    local is_anthology = plugin and plugin.isAnthologyMode and plugin:isAnthologyMode()
    local units = {}

    if flat_toc and #flat_toc > 0 then
        for i, ch in ipairs(flat_toc) do
            local title = ch.title or ("Chapter " .. tostring(ch.toc_index or i))
            local skip_non_narrative = plugin and plugin.isNonNarrativeChapter and plugin:isNonNarrativeChapter(title)
            local ch_page = tonumber(ch.page) or 1
            if not skip_non_narrative and ch_page <= max_page then
                local next_ch = flat_toc[i + 1]
                local ch_end = tonumber(ch.end_page)
                    or (next_ch and tonumber(next_ch.page) and math.max(ch_page, tonumber(next_ch.page) - 1))
                    or total_pages
                if ch_end >= start_page then
                    local bounded_end = math.min(ch_end, max_page)
                    local st_id = ch.story_id
                    local st_title = ch.story_title
                    if is_anthology and not st_id and chapter_analyzer and chapter_analyzer.getStoryForTocIndex then
                        local custom_depth = plugin.book_data and plugin.book_data.story_toc_depth
                        local st = chapter_analyzer:getStoryForTocIndex(ui, ch.toc_index or i, custom_depth)
                        if st then
                            st_id = st.story_id
                            st_title = st.story_title
                        end
                    end

                    local txt = ch.text
                    if not txt or #txt == 0 then
                        txt = extractFullChapterText(ui, chapter_analyzer, {
                            title = title,
                            page = math.max(ch_page, start_page),
                            end_page = bounded_end,
                            xpointer = (ch_page >= start_page) and ch.xpointer or nil,
                        }, next_ch, max_page)
                    end

                    if txt and #txt > 0 and chapter_analyzer and chapter_analyzer.injectPageMarkers then
                        txt = chapter_analyzer:injectPageMarkers(txt, math.max(ch_page, start_page), bounded_end)
                    end

                    if txt and #txt >= 30 then
                        table.insert(units, {
                            title = title,
                            toc_index = ch.toc_index or i,
                            page = math.max(ch_page, start_page),
                            end_page = bounded_end,
                            story_id = st_id,
                            story_title = st_title,
                            text = txt,
                        })
                    end
                end
            end
        end
    end

    -- TOC-less or empty-TOC fallback: slide across page windows
    if #units == 0 and chapter_analyzer and chapter_analyzer.getTextFromPageRange then
        local pages_per_win = opts.fallback_pages_per_chunk or M.DEFAULT_FALLBACK_PAGES_PER_CHUNK
        local p = start_page
        local seg_idx = 1
        while p <= max_page do
            local ep = math.min(max_page, p + pages_per_win - 1)
            local txt = chapter_analyzer:getTextFromPageRange(ui, p, ep, 100000)
            if txt and #txt >= 30 then
                if chapter_analyzer.injectPageMarkers then
                    txt = chapter_analyzer:injectPageMarkers(txt, p, ep)
                end
                table.insert(units, {
                    title = string.format("Pages %d-%d", p, ep),
                    toc_index = seg_idx,
                    page = p,
                    end_page = ep,
                    text = txt,
                })
                seg_idx = seg_idx + 1
            end
            p = ep + 1
        end
    end

    return M.assembleChunksFromUnits(units, opts)
end

-- Convert full chunk objects into lightweight manifest entries (no raw text)
function M.buildChunkManifestEntries(chunks)
    local entries = {}
    for _, ch in ipairs(chunks or {}) do
        table.insert(entries, {
            chunk_id = ch.chunk_id,
            index = ch.index,
            title = ch.title,
            chapter_indices = ch.chapter_indices,
            chapter_titles = ch.chapter_titles,
            start_page = ch.start_page,
            end_page = ch.end_page,
            story_id = ch.story_id,
            story_title = ch.story_title,
            char_count = ch.char_count or #(ch.text or ""),
        })
    end
    return entries
end

return M
