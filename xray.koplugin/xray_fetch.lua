-- X-Ray AI Fetching and Network Functions

local UIManager = require("ui/uimanager")
local InfoMessage = require("ui/widget/infomessage")
local ButtonDialog = require("ui/widget/buttondialog")
local logger = require("logger")
local plugin_path = ((...) or ""):match("(.-)[^%.]+$") or ""
local utils = require(plugin_path .. "xray_utils")
local SeriesManager = require(plugin_path .. "xray_seriesmanager")
local conductor = require(plugin_path .. "xray_conductor")


local function bookHasEntities(b, sm)
    if not b or type(b) ~= "table" then return false end
    if sm and sm.hasBookEntities then return sm.hasBookEntities(b) end
    if SeriesManager and SeriesManager.hasBookEntities then return SeriesManager.hasBookEntities(b) end
    return ((b.characters and #b.characters > 0) or
            (b.locations and #b.locations > 0) or
            (b.terms and #b.terms > 0) or
            (b.timeline and #b.timeline > 0)) and true or false
end

local function _truncateSafe(text, limit)
    return (utils:getTruncatedText(text, limit))
end

local function _getCurrentPage(plugin)
    return utils:getCurrentPage(plugin)
end

local M = {}

function M:isRequestTimedOut(started_at, timeout_seconds)
    return os.difftime(os.time(), started_at or os.time()) >= timeout_seconds
end

function M:cancelActiveAIRequest(reason)
    if self._active_ai_cancel then
        local ok, err = pcall(self._active_ai_cancel, reason or "AI request cancelled")
        if not ok then
            self:log("XRayPlugin: Active AI cancellation callback failed: " .. tostring(err))
        end
    end
    -- The registered callback may be stale or may have failed before reaching
    -- its owned child. A global lifecycle cancellation must not leave whatever
    -- child the helper currently owns running.
    if self.ai_helper and self.ai_helper._async_child_pid then
        self.ai_helper:cancelAsyncChild()
    end
    if self._active_sequential_pid and self.ai_helper and self.ai_helper.cancelAsyncChild then
        self.ai_helper:cancelAsyncChild(self._active_sequential_pid)
        self._active_sequential_pid = nil
    end
    self._active_ai_cancel = nil
    if self._active_ai_dialog then
        UIManager:close(self._active_ai_dialog)
        self._active_ai_dialog = nil
    end
    self._active_fetch_generation = nil
    self.bg_fetch_active = false
    self.bg_fetch_pending = false
end

-- Frees the AI helper for something the reader just asked for by stopping
-- background work. Returns false if the reader's own request is still running.
function M:stopBackgroundAIForManualRequest()
    if self._active_ai_dialog or self._timeline_job or self._timeline_summary_job
        or (self.is_sequential_scan_active and self.active_sequential_is_manual) then
        return false
    end
    if self.clearPendingBackgroundFetch then self:clearPendingBackgroundFetch() end
    if self.is_sequential_scan_active and self.cancelSequentialChapterScan then
        self:cancelSequentialChapterScan()
    end
    -- The rebuild stays queued on its entry and runs again later
    if self.cancelEntityRebuild then self:cancelEntityRebuild() end
    if self.bg_fetch_active or (self.ai_helper and self.ai_helper._async_child_pid) then
        self:cancelActiveAIRequest("Background request replaced by a manual one")
    end
    return not (self.ai_helper and self.ai_helper._async_child_pid)
end

local function sanitizeMetadata(val)
    return utils:sanitizeMetadata(val)
end


-- Unified LLM-Wiki entry points (legacy sampling & delta-merge pipelines removed)
function M:fetchFromAI()
    require("ui/network/manager"):runWhenOnline(function()
        if self.destroyed or not self.ui or not self.ui.document then return end
        if self.runInteractiveWikiFetch then
            self:runInteractiveWikiFetch(false)
        end
    end)
end

function M:updateFromAI()
    require("ui/network/manager"):runWhenOnline(function()
        if self.destroyed or not self.ui or not self.ui.document then return end
        if self.runInteractiveWikiFetch then
            self:runInteractiveWikiFetch(true)
        end
    end)
end

function M:queueSequentialChapterScan(target_chapter_indices, is_manual, on_progress, on_done, force_rescan)
    if not target_chapter_indices or #target_chapter_indices == 0 then
        if on_done then on_done(true, nil, 0) end
        return
    end
    if self.runWikiPipeline then
        self:runWikiPipeline({
            target_chapters = target_chapter_indices,
            is_manual = is_manual,
            on_progress = on_progress,
            on_done = on_done,
            force_rescan = force_rescan,
        })
    elseif on_done then
        on_done(false, "LLM-Wiki engine unavailable", 0)
    end
end

function M:cancelSequentialChapterScan()
    if self.cancelWikiScan then
        self:cancelWikiScan("sequential scan cancelled")
    end
    self.active_sequential_cancelled = true
    self.is_sequential_scan_active = false
end

function M:fetchMoreCharacters()
    if self.triggerManualWikiAnalysis then
        self:triggerManualWikiAnalysis()
    end
end

function M:fetchMoreTerms()
    if self.triggerManualWikiAnalysis then
        self:triggerManualWikiAnalysis()
    end
end

function M:fetchSingleWord(text, pos0, pos1)
    if type(text) == "table" then
        text = text.text or text.word or text.selection_text or ""
    end
    text = tostring(text or "")

    -- Local-first lookup in the book's LLM-Wiki before spending an AI request
    if text ~= "" and self.lookupWordInLocalWiki then
        local hit = self:lookupWordInLocalWiki(text)
        if hit and hit.item then
            if hit.category == "characters" and self.showCharacterDetails then
                self:showCharacterDetails(hit.item); return
            elseif hit.category == "locations" and self.showLocationDetails then
                self:showLocationDetails(hit.item); return
            elseif hit.category == "terms" and self.showTermDetails then
                self:showTermDetails(hit.item); return
            elseif hit.category == "historical_figures" and self.showHistoricalFigureDetails then
                self:showHistoricalFigureDetails(hit.item); return
            end
        end
    end

    require("ui/network/manager"):runWhenOnline(function()
        if self.destroyed or not self.ui or not self.ui.document then return end
        if self.applyLanguageLogic then pcall(function() self:applyLanguageLogic() end) end

        if self._active_ai_cancel or (self.ai_helper and self.ai_helper._async_child_pid) then
            self:cancelActiveAIRequest("Previous AI request replaced by single word lookup")
        end
        
        local current_page = _getCurrentPage(self)
        local total_pages = (type(self.ui.document.getPageCount) == "function" and self.ui.document:getPageCount()) or 1
        local reading_percent = math.floor((current_page / math.max(1, total_pages)) * 100)
        local spoiler_setting = self.ai_helper and self.ai_helper.settings and self.ai_helper.settings.spoiler_setting or "spoiler_free"
        
        local limit_percent = reading_percent
        if spoiler_setting == "full_book" then limit_percent = 100 end

        if self.ai_helper and type(self.ai_helper.hasApiKey) == "function" and not self.ai_helper:hasApiKey() then
            if self.showWelcomeCard then
                self:showWelcomeCard()
            else
                local ButtonDialog = require("ui/widget/buttondialog")
                local title, text_msg = utils:getFriendlyError("error_api", "invalid api key", self.loc)
                local err_dlg
                err_dlg = ButtonDialog:new{
                    modal = true,
                    title = title .. "\n\n" .. text_msg,
                    text = text_msg,
                    buttons = {{{ text = self.loc:t("ok") or "OK", callback = function() if err_dlg then UIManager:close(err_dlg) end end }}}
                }
                UIManager:show(err_dlg)
            end
            return
        end

        local ButtonDialog = require("ui/widget/buttondialog")
        local request_pid
        local result_file
        local is_cancelled = false
        local progress_msg
        local function cancelLookup(reason, notify_user)
            if is_cancelled then return end
            is_cancelled = true
            if request_pid and self.ai_helper and self.ai_helper.cancelAsyncChild then
                self.ai_helper:cancelAsyncChild(request_pid)
            end
            if result_file then pcall(function() os.remove(result_file) end) end
            if progress_msg then UIManager:close(progress_msg) end
            if self._active_ai_dialog == progress_msg then self._active_ai_dialog = nil end
            if self._active_ai_cancel == cancelLookup then self._active_ai_cancel = nil end
            self:log("XRayPlugin: " .. (reason or "Single word lookup cancelled"))
            if notify_user then
                UIManager:show(InfoMessage:new{ text = notify_user, timeout = 5 })
            end
        end
        local lookup_sub = text .. "\n\n" .. (self.loc:t("fetching_wait") or "This may take a moment.\nTap Cancel to stop.")
        progress_msg = ButtonDialog:new{
            modal = true,
            title = self.loc:t("looking_up_msg", _truncateSafe(text, 30)) .. "\n\n" .. lookup_sub,
            text = lookup_sub,
            tap_close_callback = function() cancelLookup("Single word lookup cancelled by user") end,
            buttons = {{{
                text = self.loc:t("cancel") or "Cancel",
                is_enter_default = true,
                callback = function() cancelLookup("Single word lookup cancelled by user") end,
            }}},
        }
        self._active_ai_dialog = progress_msg
        self._active_ai_cancel = cancelLookup
        UIManager:show(progress_msg)
        UIManager:forceRePaint()

        -- First tick: just let the dialog fully render, then yield back to event loop.
        -- Second tick: start the actual work. This two-step approach ensures the progress
        -- bar borders are fully committed to screen before the CPU starts blocking.
        UIManager:scheduleIn(0.3, function()
            if is_cancelled then return end
            if self.destroyed or not self.ui or not self.ui.document then
                cancelLookup("Single word lookup cancelled because the document or plugin is unavailable", self.loc and self.loc:t("document_unavailable") or "Document unavailable")
                return
            end
            UIManager:scheduleIn(0.3, function()
            if is_cancelled then return end
            if self.destroyed or not self.ui or not self.ui.document then
                cancelLookup("Single word lookup cancelled because the document or plugin is unavailable", self.loc and self.loc:t("document_unavailable") or "Document unavailable")
                return
            end
            if not self.chapter_analyzer then self.chapter_analyzer = require(plugin_path .. "xray_chapteranalyzer"):new() end
            
            local is_anthology = self.isAnthologyMode and self:isAnthologyMode()
            local current_story = is_anthology and self:getCurrentStory(current_page) or nil

            -- 1. Distributed chapter samples (Start/Mid/End of each chapter up to current)
            local samples, chapter_titles = self.chapter_analyzer:getDetailedChapterSamples(
                self.ui, 100, 60000, limit_percent == 100, nil, nil, current_page, current_story)
            
            -- 2. Immediate book text (Previous and Current page for maximum context relevance)
            local end_page = self.chapter_analyzer:getEndPageForCurrentPage(self.ui, current_page)
            local start_page = math.max(1, current_page - 1)
            if current_story then
                start_page = math.max(start_page, current_story.start_page)
                end_page = math.min(end_page, current_story.end_page)
            end
            local raw_book_text = self.chapter_analyzer:getTextFromPageRange(self.ui, start_page, end_page, 25000) or ""
            local book_text = raw_book_text
            -- #150: Clamp single-word lookup text so it doesn't leak remainder of the page beyond the target
            if text and text ~= "" and #raw_book_text > 0 then
                local s_pos = raw_book_text:lower():find(text:lower(), 1, true)
                if s_pos then
                    local cut_pos = math.min(#raw_book_text, s_pos + #text + 200)
                    book_text = raw_book_text:sub(1, cut_pos)
                end
            end
            
            local context_prefix = "SEARCH TARGET: \"" .. text .. "\"\n"
                .. "IMPORTANT: The reader highlighted exactly this text. It IS a meaningful term from this book.\n"
                .. "Even if the exact phrase does not appear in the page samples below, it was highlighted on the reader's current page. Treat it as a valid term and provide its definition.\n\n"
            book_text = context_prefix .. (book_text or "")
            
            -- Always inject a direct reference to ensure the AI validates the term
            if book_text and text ~= "" then
                book_text = book_text .. "\n\n[TERM HIGHLIGHTED BY READER — MUST DEFINE]: \"" .. text .. "\""
            end
            
            self:log("fetchSingleWord: extracted book_text length: " .. tostring(book_text and #book_text or 0))
            
            local context = {
                reading_percent = limit_percent,
                chapter_samples = samples,
                book_text = book_text,
                story_title = current_story and current_story.story_title or nil,
                story_id = current_story and current_story.story_id or nil,
                reader_corrections = self.getReaderCorrections
                    and self:getReaderCorrections(current_story and current_story.story_id),
            }

            local DataStorage = require("datastorage")
            local settings_xray_dir = DataStorage:getSettingsDir() .. "/xray"
            
            -- Clean up orphaned fetch files
            pcall(function()
                local ok, lfs = pcall(require, "libs/libkoreader-lfs")
                if not ok or type(lfs) ~= "table" then
                    ok, lfs = pcall(require, "lfs")
                end
                if ok and lfs and lfs.dir then
                    for file in lfs.dir(settings_xray_dir) do
                        if file:find("^sw_fetch_.*%.json$") then
                            os.remove(settings_xray_dir .. "/" .. file)
                        end
                    end
                end
            end)

            if is_cancelled then return end
            if self.destroyed or not self.ui or not self.ui.document then
                cancelLookup("Single word lookup cancelled because the document or plugin is unavailable", self.loc and self.loc:t("document_unavailable") or "Document unavailable")
                return
            end

            -- Cancel any existing background fetch child before starting targeted inline fetch
            if self.ai_helper and self.ai_helper._async_child_pid then
                self.ai_helper:cancelAsyncChild()
            end

            result_file = settings_xray_dir .. "/sw_fetch_" .. tostring(os.time()) .. ".json"
            local pid, err_code, err_msg = self.ai_helper:lookupSingleWordAsync(text, context, result_file)
            request_pid = pid
            if not request_pid then
                if progress_msg then UIManager:close(progress_msg) end
                if self._active_ai_dialog == progress_msg then self._active_ai_dialog = nil end
                if self._active_ai_cancel == cancelLookup then self._active_ai_cancel = nil end
                self:log("XRayPlugin: Failed to start async lookup: " .. tostring(err_msg or err_code))
                local ButtonDialog = require("ui/widget/buttondialog")
                local title, text_msg = utils:getFriendlyError(err_code or "error_api", err_msg or "Failed to start background process", self.loc)
                local err_dlg
                err_dlg = ButtonDialog:new{
                    modal = true,
                    title = title .. "\n\n" .. text_msg,
                    text = text_msg,
                    buttons = {{{ text = self.loc:t("ok") or "OK", callback = function() if err_dlg then UIManager:close(err_dlg) end end }}}
                }
                UIManager:show(err_dlg)
                return
            end

            local request_started_at = os.time()
            local request_timeout = 300
            local function poll()
                if is_cancelled then return end
                if self.destroyed or not self.ui or not self.ui.document then
                    cancelLookup("Single word lookup cancelled because the document or plugin is unavailable", self.loc and self.loc:t("document_unavailable") or "Document unavailable")
                    return
                end

                if not self.ai_helper or not self.ai_helper.checkAsyncResult then
                    cancelLookup("Single word lookup stopped because the AI helper is unavailable", self.loc and self.loc:t("error_api") or "AI service unavailable")
                    return
                end
                local data, p_err_code, p_err_msg = self.ai_helper:checkAsyncResult(result_file, request_pid)
                if data == nil then
                    if not self:isRequestTimedOut(request_started_at, request_timeout) then
                        UIManager:scheduleIn(2, poll)
                    else
                        cancelLookup("Single word lookup timed out")
                        local ButtonDialog = require("ui/widget/buttondialog")
                        local title, text_msg = utils:getFriendlyError("error_timeout", nil, self.loc)
                        local err_dlg
                        err_dlg = ButtonDialog:new{
                            modal = true,
                            title = title .. "\n\n" .. text_msg,
                            text = text_msg,
                            buttons = {{{ text = self.loc:t("ok") or "OK", callback = function() if err_dlg then UIManager:close(err_dlg) end end }}}
                        }
                        UIManager:show(err_dlg)
                    end
                elseif data == false then
                    if progress_msg then UIManager:close(progress_msg) end
                    if self._active_ai_dialog == progress_msg then self._active_ai_dialog = nil end
                    if self._active_ai_cancel == cancelLookup then self._active_ai_cancel = nil end
                    self:log("XRayPlugin: Single word lookup failed: " .. tostring(p_err_msg))
                    local ButtonDialog = require("ui/widget/buttondialog")
                    local title, text_msg = utils:getFriendlyError(p_err_code, p_err_msg, self.loc)
                    local err_dlg
                    err_dlg = ButtonDialog:new{
                        modal = true,
                        title = title .. "\n\n" .. text_msg,
                        text = text_msg,
                        buttons = {{{ text = self.loc:t("ok") or "OK", callback = function() if err_dlg then UIManager:close(err_dlg) end end }}}
                    }
                    UIManager:show(err_dlg)
                else
                    if progress_msg then
                        UIManager:scheduleIn(0.1, function()
                            UIManager:close(progress_msg)
                            if self._active_ai_dialog == progress_msg then self._active_ai_dialog = nil end
                            if self._active_ai_cancel == cancelLookup then self._active_ai_cancel = nil end
                            if not is_cancelled then
                                self:_processSingleWordResult(data, text, book_text, current_page)
                            end
                        end)
                    elseif not is_cancelled then
                        self:_processSingleWordResult(data, text, book_text, current_page)
                    end
                end
            end
            UIManager:scheduleIn(2, poll)
            end) -- end inner scheduleIn(0.3)
        end) -- end outer scheduleIn(0.3)
    end)
end

function M:_processSingleWordResult(result, text, book_text, current_page)
    if self.destroyed or not self.ui or not self.ui.document then return end
    local safe_text = type(text) == "string" and text or tostring(text or "")
    if type(result) ~= "table" then
        local err = self.loc:t("entity_not_found", safe_text:sub(1, 20))
        UIManager:show(InfoMessage:new{ text = err, timeout = 5 })
        return
    end

    if result.is_valid == true or result.is_valid == "true" then
        local item = result.item
        local raw_type = tostring(result.type or ""):lower():gsub("%s+", "_")
        local item_type = raw_type
        if item_type == "historical" or item_type == "historicalfigure" then
            item_type = "historical_figure"
        end
        if type(item) ~= "table" or not item.name then
            local err = result.error_message or self.loc:t("entity_not_found", safe_text:sub(1, 20))
            UIManager:show(InfoMessage:new{ text = err, timeout = 5 })
            return
        end
        
        -- Ensure tables exist before trying to merge
        self.characters = self.characters or {}
        self.locations = self.locations or {}
        self.historical_figures = self.historical_figures or {}
        self.terms = self.terms or {}

        -- Merge into our tables
        local target_list
        if item_type == "character" then
            target_list = self.characters
        elseif item_type == "location" then
            target_list = self.locations
        elseif item_type == "historical_figure" then
            target_list = self.historical_figures
        elseif item_type == "term" then
            target_list = self.terms
        end

        if target_list then
            local is_anthology = self.isAnthologyMode and self:isAnthologyMode()
            local current_story = is_anthology and self:getCurrentStory(current_page) or nil
            if is_anthology and current_story then
                item.story_id = item.story_id or current_story.story_id
                item.story_title = item.story_title or current_story.story_title
            end

            -- Resolve current chapter title for history tracking
            local chapter_title = nil
            if self.ui and self.ui.document and current_page then
                local toc = utils:flattenTOC(self.ui.document:getToc())
                if toc then
                    local max_p = -1
                    for _, entry in ipairs(toc) do
                        if entry.page then
                            local p = tonumber(entry.page)
                            if p and p <= current_page and p >= max_p then
                                max_p = p
                                chapter_title = entry.title
                            end
                        end
                    end
                end
            end

            local category = item_type == "historical_figure" and "historical_figures" or (item_type .. "s")
            if self.applyNameChoices then
                item = self:applyNameChoices({ item }, category, item.story_id)[1]
            end
            if self.restoreDeletedByLookup then
                self:restoreDeletedByLookup(item, category, item.story_id)
            end

            -- Check if already exists (case-insensitive)
            local found = false
            for _, existing in ipairs(target_list) do
                local name_match = (existing.name or ""):lower() == (item.name or ""):lower()
                local story_match = true
                if is_anthology and current_story then
                    local ex_st = existing.story_id or (self.resolveEntityStory and self:resolveEntityStory(existing))
                    story_match = (ex_st == (item.story_id or current_story.story_id))
                end
                if name_match and story_match then
                    local cur_chap = 1
                    if self.getCurrentChapterIndex then
                        cur_chap = self:getCurrentChapterIndex() or 1
                    end
                    local preserved_states = existing.states
                    -- Update description/role while preserving states table if present
                    for k, v in pairs(item) do
                        if k ~= "states" or not preserved_states then
                            existing[k] = v
                        end
                    end
                    existing.states = preserved_states

                    if existing.states and #existing.states > 0 then
                        local has_unlocked = false
                        for _, st in ipairs(existing.states) do
                            local st_chap = st.chapter_index or 1
                            local st_page = st.page_hint or 0
                            if st_chap < cur_chap or (st_chap == cur_chap and st_page <= current_page) then
                                has_unlocked = true
                                break
                            end
                        end
                        if not has_unlocked then
                            local desc_k = item_type == "historical_figure" and "biography" or "description"
                            local sw_desc = item[desc_k] or item.description or ""
                            local new_st = {
                                chapter_index = cur_chap,
                                chapter_title = chapter_title or ("Chapter " .. tostring(cur_chap)),
                                page_hint = current_page,
                                chapter_pct = 0.0,
                                ch_start_page = current_page,
                                ch_end_page = current_page,
                                role = item.role or existing.role or "Character",
                                status = item.status or existing.status or "alive",
                                description = sw_desc,
                                evidence = "Lookup at page " .. tostring(current_page)
                            }
                            table.insert(existing.states, 1, new_st)
                        end
                    end
                    if existing.visible_from and (existing.visible_from.chapter_index > cur_chap or (existing.visible_from.chapter_index == cur_chap and (existing.visible_from.page_hint or 0) > current_page)) then
                        existing.visible_from.chapter_index = cur_chap
                        existing.visible_from.page_hint = current_page
                        existing.visible_from.chapter_pct = 0.0
                    end
                    
                    -- Record history for single word lookup
                    local desc_key = item_type == "historical_figure" and "biography" or "description"
                    if existing[desc_key] and existing[desc_key] ~= "" then
                        existing.history = existing.history or {}
                        local dup = false
                        for _, entry in ipairs(existing.history) do
                            if entry.page == current_page then
                                entry[desc_key] = existing[desc_key]
                                entry.chapter = chapter_title or entry.chapter
                                dup = true; break
                            end
                        end
                        if not dup then
                            local hist_entry = { page = current_page, chapter = chapter_title or "" }
                            hist_entry[desc_key] = existing[desc_key]
                            table.insert(existing.history, hist_entry)
                        end
                    end
                    found = true
                    break
                end
            end
            if not found then
                local desc_key = item_type == "historical_figure" and "biography" or "description"
                if item[desc_key] and item[desc_key] ~= "" then
                    local hist_entry = { page = current_page, chapter = chapter_title or "" }
                    hist_entry[desc_key] = item[desc_key]
                    item.history = { hist_entry }
                end
                table.insert(target_list, item)
            end
            
            target_list = self:deduplicateByName(target_list, "name")
            if item_type == "character" then
                self.characters = target_list
            elseif item_type == "location" then
                self.locations = target_list
            elseif item_type == "historical_figure" then
                self.historical_figures = target_list
            elseif item_type == "term" then
                self.terms = target_list
            end

            -- Sort and save cache
            self:sortDataByFrequency(target_list, book_text, "name")
            if not self.cache_manager then self.cache_manager = require(plugin_path .. "xray_cachemanager"):new() end
            
            local doc_file = self.ui and self.ui.document and self.ui.document.file
            if not self.book_data then
                self.book_data = (doc_file and self.cache_manager:loadCache(doc_file)) or {}
            end
            local updated = self.book_data
            updated.characters = self.characters
            updated.locations = self.locations
            updated.historical_figures = self.historical_figures
            updated.terms = self.terms
            updated.timeline = self.timeline
            updated.book_type = self.book_type or updated.book_type
            updated.author_info = self.author_info or updated.author_info
            updated.images = (self.images and #self.images > 0 and self.images) or updated.images or (self.book_data and self.book_data.images)
            updated.last_fetch_page = updated.last_fetch_page
            
            if doc_file then
                self.cache_manager:asyncSaveCache(doc_file, updated)
            end

            -- Update entity underlines for the newly fetched entity if feature is enabled
            local settings = self.ai_helper and self.ai_helper.settings or {}
            if settings.entity_footnotes_enabled == true then
                if self.addEntityToUnderlines then
                    self:addEntityToUnderlines(item, item_type)
                elseif self.scanBookForEntities then
                    self:scanBookForEntities()
                end
            end
        end
        
        -- Always show result if it's valid, even if it didn't merge into a target_list
        self.lookup_manager:showResult(item, item_type)
    else
        local err = result.error_message or self.loc:t("entity_not_found", safe_text:sub(1, 20))
        UIManager:show(InfoMessage:new{ text = err, timeout = 5 })
    end
end


function M:updateEntityDescPreservingPrior(existing, new_desc, key)
    if not existing then return nil end
    if self.isExternalEntry and self:isExternalEntry(existing) then return nil end
    if not new_desc or new_desc == "" then return nil end
    local field = key or "description"
    local exist_desc = existing[field] or existing.description or ""
    if type(exist_desc) == "string" and exist_desc:find("%[From Book [%d%.]+%]") then
        local prior_parts = {}
        for sec in (exist_desc .. "\n\n"):gmatch("(.-)\n%s*\n+") do
            local trimmed = sec:match("^%s*(.-)%s*$")
            if trimmed and trimmed:find("^%[From Book [%d%.]+%]") then
                table.insert(prior_parts, trimmed)
            end
        end
        if #prior_parts > 0 then
            local combined = SeriesManager.reorderSeriesDescription(new_desc .. "\n\n" .. table.concat(prior_parts, "\n\n"))
            existing[field] = combined
            if field ~= "description" then existing.description = combined end
            return new_desc
        end
    end
    existing[field] = new_desc
    if field ~= "description" then existing.description = new_desc end
    return new_desc
end

function M:markSeriesSyncDirty(slug, index, title, author, doc_file, has_explicit_index)
    if not slug or not index then return end
    self._pending_series_sync = {
        slug = slug,
        index = index,
        title = title,
        author = author,
        doc_file = doc_file,
        has_explicit_index = has_explicit_index
    }
end

function M:flushSeriesSync()
    local pending = self._pending_series_sync
    if not pending or not self.series_manager then return end
    self._pending_series_sync = nil

    local book_data = self.book_data
    if not book_data and pending.doc_file and self.cache_manager then
        book_data = self.cache_manager:loadCache(pending.doc_file)
    end
    if not book_data then return end

    if pending.title and not (book_data.title or book_data.book_title) then
        book_data.book_title = pending.title
    end
    if pending.author and not (book_data.author or book_data.book_author or book_data.authors) then
        book_data.author = pending.author
    end

    pcall(function()
        self.series_manager:syncBookToSeriesCache(
            pending.slug,
            pending.index,
            book_data,
            pending.doc_file,
            pending.has_explicit_index
        )
        self:log("XRayPlugin: Flushed deferred series sync for " .. tostring(pending.slug))
    end)
end


function M:fetchAuthorInfo()
    if self.destroyed or not self.ui or not self.ui.document then return end
    local doc_file = self.ui.document.file
    if not doc_file then return end

    if self._active_ai_cancel or (self.ai_helper and self.ai_helper._async_child_pid) then
        self:cancelActiveAIRequest("Previous AI request replaced by author info fetch")
    end

    if not self.ai_helper then
        local AIHelper = require(plugin_path .. "xray_aihelper")
        self.ai_helper = AIHelper
        self.ai_helper:init(self.path)
    end
    if self.applyLanguageLogic then pcall(function() self:applyLanguageLogic() end) end
    if not self.ai_helper:hasApiKey() then
        local ButtonDialog = require("ui/widget/buttondialog")
        local key_dlg
        key_dlg = ButtonDialog:new{
            modal = true,
            title = self.loc:t("error_no_api_key") or "API Key Required",
            buttons = {{{ text = self.loc:t("ok") or "OK", callback = function() if key_dlg then UIManager:close(key_dlg) end end }}}
        }
        UIManager:show(key_dlg)
        return
    end

    local props = self.ui.document:getProps() or {}
    local title = sanitizeMetadata(props.title)
    local author = sanitizeMetadata(props.authors)
    local wait_msg
    local request_pid
    local result_file
    local is_cancelled = false
    local ButtonDialog = require("ui/widget/buttondialog")

    local function cancelActiveRequest(reason)
        if is_cancelled then return end
        is_cancelled = true
        if request_pid and self.ai_helper and self.ai_helper.cancelAsyncChild then
            self.ai_helper:cancelAsyncChild(request_pid)
        end
        if result_file then
            pcall(function() os.remove(result_file) end)
        end
        if wait_msg then
            local dlg = wait_msg
            wait_msg = nil
            dlg.tap_close_callback = nil
            UIManager:close(dlg)
        end
        if self._active_ai_dialog == wait_msg then self._active_ai_dialog = nil end
        if self._active_ai_cancel == cancelActiveRequest then self._active_ai_cancel = nil end
        self:log("XRayPlugin: " .. (reason or "Author fetch cancelled"))
    end

    wait_msg = ButtonDialog:new{
        modal = true,
        title = (self.loc:t("fetching_author", "AI") or "Fetching Author...") .. "\n\n" .. title .. " - " .. author,
        tap_close_callback = function()
            cancelActiveRequest("Author fetch cancelled by user")
        end,
        buttons = {{{
            text = self.loc:t("cancel") or "Cancel",
            is_enter_default = true,
            callback = function()
                cancelActiveRequest("Author fetch cancelled by user")
            end
        }}}
    }
    self._active_ai_dialog = wait_msg
    self._active_ai_cancel = cancelActiveRequest
    UIManager:show(wait_msg)

    UIManager:scheduleIn(0.5, function()
        if is_cancelled or self.destroyed or not self.ui or not self.ui.document then
            cancelActiveRequest("Author fetch stopped because plugin was destroyed or document closed")
            return
        end
        
        if not self.chapter_analyzer then
            local ChapterAnalyzer = require(plugin_path .. "xray_chapteranalyzer")
            self.chapter_analyzer = ChapterAnalyzer:new()
        end
        local book_text = self.chapter_analyzer:getTextForAnalysis(self.ui, 1000, nil, self.ui:getCurrentPage())
        local context = { book_text = book_text }
        
        local pid, res_file_or_err, err_msg = self.ai_helper:startAIRequest(title, author, context, "author_only")
        if not pid then
            local err_code = res_file_or_err
            if wait_msg then
                local dlg = wait_msg
                wait_msg = nil
                dlg.tap_close_callback = nil
                UIManager:close(dlg)
            end
            if self._active_ai_dialog == wait_msg then self._active_ai_dialog = nil end
            if self._active_ai_cancel == cancelActiveRequest then self._active_ai_cancel = nil end

            local friendly_title, friendly_text = utils:getFriendlyError(err_code, err_msg, self.loc)
            local display_msg = friendly_title or (self.loc:t("error") or "Error")
            if friendly_text and friendly_text ~= "" then
                display_msg = display_msg .. "\n\n" .. friendly_text
            end
            local err_dlg
            err_dlg = ButtonDialog:new{
                modal = true,
                title = display_msg,
                buttons = {{{ text = self.loc:t("ok") or "OK", callback = function() if err_dlg then UIManager:close(err_dlg) end end }}}
            }
            UIManager:show(err_dlg)
            return
        end
        request_pid = pid
        result_file = res_file_or_err

        local request_started_at = os.time()
        local request_timeout = 600
        local function poll()
            if is_cancelled then return end
            if self.destroyed or not self.ui or not self.ui.document then
                cancelActiveRequest("Author fetch stopped because plugin was destroyed or document closed")
                return
            end
            if os.time() - request_started_at > request_timeout then
                cancelActiveRequest("Author fetch timed out")
                local to_dlg
                local to_title = self.loc:t("error") or "Error"
                local to_text = self.loc:t("error_timeout") or "Request timed out"
                to_dlg = ButtonDialog:new{
                    modal = true,
                    title = to_title .. "\n\n" .. to_text,
                    text = to_text,
                    buttons = {{{ text = self.loc:t("ok") or "OK", callback = function() if to_dlg then UIManager:close(to_dlg) end end }}}
                }
                UIManager:show(to_dlg)
                return
            end
            local res, err_code, err_msg = self.ai_helper:checkAsyncResult(result_file, request_pid)
            if is_cancelled then return end
            if res == nil then
                UIManager:scheduleIn(1, poll)
            else
                if is_cancelled then return end
                if self._active_ai_dialog == wait_msg then self._active_ai_dialog = nil end
                if self._active_ai_cancel == cancelActiveRequest then self._active_ai_cancel = nil end
                if wait_msg then
                    local dlg = wait_msg
                    wait_msg = nil
                    dlg.tap_close_callback = nil
                    UIManager:close(dlg)
                end
                pcall(function() os.remove(result_file) end)

                if is_cancelled then return end

                local author_data = (type(res) == "table" and (res.author_info or res)) or nil
                if not author_data or not (author_data.author or author_data.name or author_data.author_bio or author_data.description) then
                    if is_cancelled then return end
                    local utils = require(plugin_path .. "xray_utils")
                    local err_title, text = utils:getFriendlyError(err_code, err_msg, self.loc)
                    local display_msg = err_title or "Error"
                    if text and text ~= "" then
                        display_msg = display_msg .. "\n\n" .. text
                    end
                    local err_box
                    err_box = ButtonDialog:new{
                        modal = true,
                        title = display_msg,
                        buttons = {{{ text = self.loc:t("ok") or "OK", callback = function() if err_box then UIManager:close(err_box) end end }}}
                    }
                    UIManager:show(err_box)
                    return
                end

                self.author_info = { 
                    name = sanitizeMetadata(author_data.author or author_data.name or author), 
                    description = sanitizeMetadata(author_data.author_bio or author_data.description or self.loc:t("msg_no_bio") or "No biography available."), 
                    birthDate = sanitizeMetadata(author_data.author_birth or author_data.birthDate or "---"), 
                    deathDate = sanitizeMetadata(author_data.author_death or author_data.deathDate or "---") 
                }
                if not self.cache_manager then self.cache_manager = require(plugin_path .. "xray_cachemanager"):new() end
                if not self.book_data then
                    self.book_data = self.cache_manager:loadCache(doc_file) or {}
                end
                local cache = self.book_data
                cache.author_info = self.author_info
                cache.author = self.author_info.name
                cache.author_bio = self.author_info.description
                cache.author_birth = self.author_info.birthDate
                cache.author_death = self.author_info.deathDate
                
                -- Store book_type if AI detected it during author fetch
                if author_data.book_type then
                    cache.book_type = author_data.book_type
                    self.book_type = author_data.book_type
                end
                cache.images = (self.images and #self.images > 0 and self.images) or cache.images or (self.book_data and self.book_data.images)
                cache.timeline_event_len = (self.ai_helper and self.ai_helper.settings and self.ai_helper.settings.timeline_event_len) or cache.timeline_event_len or 200
                cache.last_fetch_page = self.book_data and self.book_data.last_fetch_page
                cache.story_fetch_state = self.book_data and self.book_data.story_fetch_state
                
                self.cache_manager:asyncSaveCache(doc_file, cache)
                self:showAuthorInfo()
            end
        end
        UIManager:scheduleIn(1, poll)
    end)
end

function M:checkWeeklyUpdate(retry_count)
    if not self.ai_helper or not self.ai_helper.settings then return end

    local last_check = self.ai_helper.settings.last_update_check or 0
    local now = os.time()
    local week_seconds = 7 * 24 * 60 * 60

    if (now - last_check) > week_seconds then
        -- Busy check: defer if another AI request or unit scan is running
        local is_busy = self.bg_fetch_pending or self.bg_fetch_active or self._unit_scan_in_progress
            or self.is_sequential_scan_active
            or self._active_ai_cancel or (self.ai_helper and self.ai_helper._async_child_pid)
        if is_busy then
            local current_retry = retry_count or 0
            if current_retry < 3 then
                self:log("XRayPlugin: Deferring weekly update check because background activity is active (attempt " .. tostring(current_retry + 1) .. "/3)")
                UIManager:scheduleIn(15, function()
                    if self.destroyed or not self.ui or not self.ui.document then return end
                    self:checkWeeklyUpdate(current_retry + 1)
                end)
                return
            end
        end

        local utils = require(plugin_path .. "xray_utils")
        if utils and utils.isSilentNetworkAvailable and utils:isSilentNetworkAvailable() then
            self:log("XRayPlugin: Triggering weekly silent update check")
            local document = self.ui and self.ui.document
            local updater = require(plugin_path .. "xray_updater")

            conductor.runSlot(self, {
                task = "weekly_update_check",
                priority = "idle_bg",
                min_free_kb = 25 * 1024,
                dedupe_key = "xray:weekly_update_check",
                subprocess = true,
                document = document,
                run = function(done)
                    updater.checkSilentForUpdates(self.loc, self.ai_helper.settings.beta_channel_enabled, {
                        should_show = function()
                            return not self.destroyed and self.ui and self.ui.document == document
                        end,
                        on_done = function(status, release)
                            done()
                            if self.destroyed then return end
                            local done_now = os.time()
                            if status == "shown" or status == "up_to_date" then
                                self:log("XRayPlugin: Weekly update check finished with status '" .. tostring(status) .. "', stamping 7-day interval")
                                self.ai_helper:saveSettings({ last_update_check = done_now })
                            elseif status == "error" then
                                self:log("XRayPlugin: Weekly update check failed with error, backing off for 24 hours")
                                -- Stamp 24 hours retry backoff (now - 6 days)
                                self.ai_helper:saveSettings({ last_update_check = done_now - week_seconds + (24 * 60 * 60) })
                            elseif status == "suppressed_update" then
                                self:log("XRayPlugin: Weekly update found but dialog suppressed (book closed/inactive), leaving timestamp unstamped")
                            end
                        end,
                    })
                end,
                on_rejected = function(reason)
                    self:log("XRayPlugin: Weekly update check deferred by Conductor (" .. tostring(reason) .. ")")
                end,
            })
        else
            self:log("XRayPlugin: Skipping weekly update check (offline)")
        end
    end
end

function M:mergeSeriesContext(cache_data, series_info, book_text, skip_save)
    if not cache_data or not series_info then return end

    self.characters = self.characters or {}
    self.locations = self.locations or {}
    self.terms = self.terms or {}
    self.timeline = self.timeline or {}

    local function filterPrior(tbl)
        local filtered = {}
        for _, item in ipairs(tbl or {}) do
            -- Untouched promoted copies are dropped too, so they are copied afresh below
            -- Entries the user edited are always kept
            if item and (item.user_edits or item.name_backup or (item.source ~= "series_prior"
                    and not (self.isUntouchedPriorCopy and self:isUntouchedPriorCopy(item)))) then
                table.insert(filtered, item)
            end
        end
        return filtered
    end

    self.characters = filterPrior(self.characters)
    self.locations = filterPrior(self.locations)
    self.terms = filterPrior(self.terms)
    self.timeline = filterPrior(self.timeline)

    local doc_file = self.ui and self.ui.document and self.ui.document.file
    local props = self.ui and self.ui.document and self.ui.document.getProps and self.ui.document:getProps() or {}
    local cur_title = props.title or (self.book_data and (self.book_data.book_title or self.book_data.title))

    local function buildSeriesPriorCopy(source_item, idx, desc_key)
        local copy = {}
        for k, v in pairs(source_item) do copy[k] = v end
        local final_state = type(source_item.states) == "table" and source_item.states[#source_item.states]
        if final_state then
            -- Every update path keeps the entry's own text and role current, while states can lag
            -- behind, so states only fill gaps. Status changes are recorded in states.
            local function fill(key, value)
                if (not copy[key] or copy[key] == "") and value and value ~= "" then
                    copy[key] = value
                end
            end
            fill(desc_key, copy.description)
            fill(desc_key, final_state[desc_key] or final_state.description)
            fill("role", final_state.role)
            if final_state.status and final_state.status ~= "" then
                copy.status = final_state.status
            end
        end
        -- Prior-book Horizon coordinates must not gate visibility in the current book
        copy.visible_from = nil
        copy.alias_visible_from = nil
        copy.states = nil
        copy.history = nil
        copy.source = "series_prior"
        copy.is_series = true
        copy.from_series = true
        copy.source_book = idx
        return copy
    end

    local prior_indices = SeriesManager.priorIndicesIn(cache_data.books, series_info.index or 1)
    for _, idx in ipairs(prior_indices) do
        local book_path_for_idx = cache_data.book_paths and cache_data.book_paths[idx]
        local is_self = (doc_file and book_path_for_idx and doc_file == book_path_for_idx)
        local book_data = cache_data.books and cache_data.books[idx]
        if book_data and not is_self and (not cur_title or not book_data.title or book_data.title:lower() ~= cur_title:lower()) then
            local incoming_characters = book_data.characters or {}
            if self.filterSeriesItems then
                incoming_characters = self:filterSeriesItems(incoming_characters, "characters", cache_data, prior_indices, idx)
            end
            for _, new_char in ipairs(incoming_characters) do
                if new_char and new_char.name and new_char.name ~= "" then
                    local found = false
                    local lower_name = new_char.name:lower()
                    for _, existing_char in ipairs(self.characters) do
                        if existing_char and existing_char.name then
                            local matches = false
                            if existing_char.name:lower() == lower_name then
                                matches = true
                            else
                                for _, alias in ipairs(existing_char.aliases or {}) do
                                    if type(alias) == "string" and alias:lower() == lower_name then
                                        matches = true
                                        break
                                    end
                                end
                            end
                            
                            if matches then
                                found = true
                                existing_char.is_series = true
                                existing_char.from_series = true
                                local prefix = string.format("[From Book %s] ", SeriesManager.formatIndex(idx))
                                local clean_desc = (new_char.description or ""):gsub("^%[From Book [%d%.]+%]%s*", "")
                                if clean_desc ~= "" then
                                    local exist_desc = existing_char.description or ""
                                    if not exist_desc:find(prefix, 1, true) then
                                        if exist_desc ~= "" then
                                            existing_char.description = exist_desc .. "\n\n" .. prefix .. clean_desc
                                        else
                                            existing_char.description = prefix .. clean_desc
                                        end
                                    end
                                    existing_char.description = SeriesManager.reorderSeriesDescription(existing_char.description)
                                end
                                break
                            end
                        end
                    end
                    
                    if not found then
                        local char_copy = buildSeriesPriorCopy(new_char, idx, "description")
                        char_copy.sort_order = 10000 + idx * 1000 + (tonumber(char_copy.sort_order) or #self.characters)
                        table.insert(self.characters, char_copy)
                    end
                end
            end

            local incoming_locations = book_data.locations or {}
            if self.filterSeriesItems then
                incoming_locations = self:filterSeriesItems(incoming_locations, "locations", cache_data, prior_indices, idx)
            end
            for _, new_loc in ipairs(incoming_locations) do
                if new_loc and new_loc.name and new_loc.name ~= "" then
                    local found = false
                    local lower_name = new_loc.name:lower()
                    for _, existing_loc in ipairs(self.locations) do
                        if existing_loc and existing_loc.name then
                            if existing_loc.name:lower() == lower_name then
                                found = true
                                existing_loc.is_series = true
                                existing_loc.from_series = true
                                local prefix = string.format("[From Book %s] ", SeriesManager.formatIndex(idx))
                                local clean_desc = (new_loc.description or ""):gsub("^%[From Book [%d%.]+%]%s*", "")
                                if clean_desc ~= "" then
                                    local exist_desc = existing_loc.description or ""
                                    if not exist_desc:find(prefix, 1, true) then
                                        if exist_desc ~= "" then
                                            existing_loc.description = exist_desc .. "\n\n" .. prefix .. clean_desc
                                        else
                                            existing_loc.description = prefix .. clean_desc
                                        end
                                    end
                                    existing_loc.description = SeriesManager.reorderSeriesDescription(existing_loc.description)
                                end
                                break
                            end
                        end
                    end
                    if not found then
                        local loc_copy = buildSeriesPriorCopy(new_loc, idx, "description")
                        table.insert(self.locations, loc_copy)
                    end
                end
            end

            local incoming_terms = book_data.terms or {}
            if self.filterSeriesItems then
                incoming_terms = self:filterSeriesItems(incoming_terms, "terms", cache_data, prior_indices, idx)
            end
            for _, new_term in ipairs(incoming_terms) do
                if new_term and new_term.name and new_term.name ~= "" then
                    local found = false
                    local lower_name = new_term.name:lower()
                    for _, existing_term in ipairs(self.terms) do
                        if existing_term and existing_term.name then
                            if existing_term.name:lower() == lower_name then
                                found = true
                                existing_term.is_series = true
                                existing_term.from_series = true
                                local prefix = string.format("[From Book %s] ", SeriesManager.formatIndex(idx))
                                local clean_def = (new_term.definition or ""):gsub("^%[From Book [%d%.]+%]%s*", "")
                                if clean_def ~= "" then
                                    local exist_def = existing_term.definition or ""
                                    if not exist_def:find(prefix, 1, true) then
                                        if exist_def ~= "" then
                                            existing_term.definition = exist_def .. "\n\n" .. prefix .. clean_def
                                        else
                                            existing_term.definition = prefix .. clean_def
                                        end
                                    end
                                    existing_term.definition = SeriesManager.reorderSeriesDescription(existing_term.definition)
                                end
                                break
                            end
                        end
                    end
                    if not found then
                        local term_copy = buildSeriesPriorCopy(new_term, idx, "definition")
                        table.insert(self.terms, term_copy)
                    end
                end
            end

            local events = {}
            for _, new_event in ipairs(book_data.timeline or {}) do
                if new_event and new_event.event and new_event.event ~= "" then
                    table.insert(events, new_event.event)
                end
            end
            if #events > 0 then
                local book_title = book_data.title or (cache_data.books and cache_data.books[idx] and cache_data.books[idx].title) or ""
                local label
                if book_title and book_title ~= "" then
                    label = string.format("[Book %s: %s]", SeriesManager.formatIndex(idx), book_title)
                else
                    label = string.format("[Book %s]", SeriesManager.formatIndex(idx))
                end
                local consolidated_event = table.concat(events, "\n\n")
                local ev_copy = {
                    chapter = label,
                    event = consolidated_event,
                    page = -1000 + idx,
                    source = "series_prior",
                    source_book = idx
                }
                table.insert(self.timeline, ev_copy)
            end
        end
    end

    local toc = self.ui and self.ui.document and self.ui.document.getToc and utils:flattenTOC(self.ui.document:getToc()) or {}
    self:assignTimelinePages(self.timeline, toc, true)
    if self.filterOrphanTimelineEvents then
        self.timeline = self:filterOrphanTimelineEvents(self.timeline, toc)
    end
    self:sortTimelineByTOC(self.timeline)
    if self.applyTimelineChoices then self:applyTimelineChoices() end

    -- Re-sort characters by frequency against current book text if provided
    local text_for_sort = book_text or self.book_text or ""
    if self.characters and #self.characters > 0 and text_for_sort ~= "" then
        self:sortDataByFrequency(self.characters, text_for_sort, "name")
    end

    self.series_context_loaded = true
    if not skip_save then
        if not self.cache_manager then
            self.cache_manager = require(plugin_path .. "xray_cachemanager"):new()
        end
        local book_path = self.ui and self.ui.document and self.ui.document.file
        if book_path then
            if not self.book_data then
                self.book_data = self.cache_manager:loadCache(book_path) or {}
            end
            local cache = self.book_data
            cache.series_context_loaded = true
            cache.series_slug = series_info.slug
            if series_info.index then
                cache.series_index = series_info.index
            end
            if series_info.name then
                cache.series = series_info.name
            end
            cache.characters = self.characters
            cache.locations = self.locations
            cache.terms = self.terms
            cache.timeline = self.timeline
            cache.images = (self.images and #self.images > 0 and self.images) or cache.images or (self.book_data and self.book_data.images)
            cache.timeline_event_len = (self.ai_helper and self.ai_helper.settings and self.ai_helper.settings.timeline_event_len) or cache.timeline_event_len or 200
            cache.last_fetch_page = self.book_data and self.book_data.last_fetch_page
            cache.story_fetch_state = self.book_data and self.book_data.story_fetch_state
            self.cache_manager:asyncSaveCache(book_path, cache)
            self.book_data = cache
        end
    end
    local settings = self.ai_helper and self.ai_helper.settings or {}
    if self.scanBookForEntities and settings.entity_footnotes_enabled == true then
        self:scanBookForEntities()
    end
end

function M:fetchSeriesContext(is_silent, init_wait_dialog, cancel_ref)
    if self.flushSeriesSync then
        self:flushSeriesSync()
    end

    local function closeInitWait()
        if init_wait_dialog then
            UIManager:close(init_wait_dialog)
            init_wait_dialog = nil
        end
    end

    if cancel_ref and cancel_ref.cancelled then
        self:log("XRayPlugin: Series: fetchSeriesContext early exit: cancel_ref is cancelled")
        closeInitWait()
        return
    end

    if not self.ui or not self.ui.document then
        self:log("XRayPlugin: Series: fetchSeriesContext called with no document/ui, aborting")
        closeInitWait()
        return
    end

    if not self.ai_helper or not self.ai_helper.settings or not self.ai_helper.settings.series_context_enabled then
        self:log("XRayPlugin: Series: fetchSeriesContext early exit: setting series_context_enabled is false or nil")
        closeInitWait()
        return
    end

    local props = self.ui.document:getProps() or {}
    local title = sanitizeMetadata(props.title)
    local author = sanitizeMetadata(props.authors)

    self:log("XRayPlugin: Series: fetchSeriesContext starting for: title=" .. tostring(title) .. ", author=" .. tostring(author))
    if self.applyLanguageLogic then pcall(function() self:applyLanguageLogic() end) end

    if init_wait_dialog and self.ai_helper then self.ai_helper:setTrapWidget(init_wait_dialog) end
    local series_info = (self.series_manager and self.series_manager.getSeriesInfo and self.series_manager:getSeriesInfo(self.book_data, props, title, author, self.ai_helper))
        or (self.series_manager and self.series_manager.detectSeries and self.series_manager:detectSeries(props, title, author, self.ai_helper))
    if init_wait_dialog and self.ai_helper then self.ai_helper:resetTrapWidget() end
    if cancel_ref and cancel_ref.cancelled then
        self:log("XRayPlugin: Series: fetchSeriesContext cancelled after detectSeries")
        closeInitWait()
        return
    end

    if not series_info or not series_info.name or not series_info.index or series_info.index <= 1 then
        self:log("XRayPlugin: Series: No series detected or current book is the first one in the series. series_info=" .. (series_info and ("name=" .. tostring(series_info.name) .. ", index=" .. tostring(series_info.index)) or "nil"))
        closeInitWait()
        if not is_silent then
            UIManager:show(InfoMessage:new{
                text = self.loc:t("series_no_prior_detected") or "No prior books detected for this series.",
                timeout = 5
            })
        end
        return
    end

    local slug = series_info.slug
    self:log("XRayPlugin: Series: Detected series=" .. series_info.name .. ", index=" .. tostring(series_info.index) .. ", slug=" .. tostring(slug))

    local cache_data = self.series_manager:loadSeriesCache(slug) or { books = {} }
    cache_data.books = cache_data.books or {}

    if init_wait_dialog and self.ai_helper then self.ai_helper:setTrapWidget(init_wait_dialog) end
    local doc_file = self.ui and self.ui.document and self.ui.document.file
    local prior_books = self.series_manager:getPriorBookList(series_info, author, self.ai_helper, doc_file)
    if init_wait_dialog and self.ai_helper then self.ai_helper:resetTrapWidget() end
    if cancel_ref and cancel_ref.cancelled then
        self:log("XRayPlugin: Series: fetchSeriesContext cancelled after getPriorBookList")
        closeInitWait()
        return
    end

    if #prior_books == 0 then
        self:log("XRayPlugin: Series: getPriorBookList returned empty list, using generated placeholders")
        for _, i in ipairs(SeriesManager.wholeIndicesBefore(series_info.index)) do
            table.insert(prior_books, {
                index = i,
                title = string.format("%s (Book %d)", series_info.name, i),
                author = author or "Unknown Author"
            })
        end
    else
        self:log("XRayPlugin: Series: getPriorBookList returned " .. tostring(#prior_books) .. " prior books")
    end

    local missing_books = {}
    local books_needing_timeline_summary = {}

    for _, book in ipairs(prior_books) do
        local idx = book.index
        local cached_book = cache_data.books and cache_data.books[idx]

        -- If missing, roster stub, non-local, or manual refresh: check local device storage first
        local has_entities = bookHasEntities(cached_book, self.series_manager)
        if not cached_book or not has_entities or cached_book.source ~= "local_xray" or not is_silent then
            local check_path = book.path or (cache_data.book_paths and cache_data.book_paths[idx]) or doc_file
            local local_book = self.series_manager and self.series_manager.findLocalBookXRay and self.series_manager:findLocalBookXRay(series_info, idx, check_path, book.title, self.cache_manager, not is_silent)
            if bookHasEntities(local_book, self.series_manager) then
                cached_book = local_book
                cache_data.books[idx] = local_book
                has_entities = true
                self:log("XRayPlugin: Series: Found local X-Ray data on device for Book " .. tostring(idx) .. ": " .. tostring(book.title))
            end
        end

        if cached_book and has_entities then
            self:log("XRayPlugin: Series: Cache HIT for book index " .. tostring(idx) .. " (" .. (cached_book.source or "cached") .. "): " .. tostring(book.title))
            if cached_book.source == "local_xray" and cached_book.timeline and #cached_book.timeline > 1 and not cached_book.timeline_summarized then
                table.insert(books_needing_timeline_summary, { index = idx, book = cached_book })
            end
        else
            self:log("XRayPlugin: Series: Cache MISS for book index " .. tostring(idx) .. ": " .. tostring(book.title))
            table.insert(missing_books, book)
        end
    end

    if #missing_books == 0 and #books_needing_timeline_summary == 0 then
        self:log("XRayPlugin: Series: All prior books are already cached. Merging context immediately.")
        closeInitWait()
        self:mergeSeriesContext(cache_data, series_info)
        if not is_silent then
            local count = #prior_books
            local loaded_msg = self.loc:t("series_context_loaded", count)
            UIManager:show(InfoMessage:new{
                text = loaded_msg,
                timeout = 5
            })
        end
        return
    end

    local NetworkMgr = require("ui/network/manager")
    local is_online = NetworkMgr and NetworkMgr.isOnline and NetworkMgr:isOnline()
    if #missing_books == 0 and not is_online then
        self:log("XRayPlugin: Series: Device offline. Merging local series context with raw chapter timeline events.")
        closeInitWait()
        self:mergeSeriesContext(cache_data, series_info)
        if not is_silent then
            local count = #prior_books
            local loaded_msg = self.loc:t("series_context_loaded", count)
            UIManager:show(InfoMessage:new{
                text = loaded_msg,
                timeout = 5
            })
        end
        return
    end

    local total_tasks = #books_needing_timeline_summary + #missing_books
    self:log("XRayPlugin: Series: Needs " .. tostring(#books_needing_timeline_summary) .. " timeline summaries and " .. tostring(#missing_books) .. " AI book fetches. Running when online.")

    NetworkMgr:runWhenOnline(function()
        closeInitWait()
        if cancel_ref and cancel_ref.cancelled then
            self:log("XRayPlugin: Series: runWhenOnline fired after user cancelled")
            return
        end
        local is_cancelled = cancel_ref and cancel_ref.cancelled or false
        local wait_msg

        local function showProgress(current_idx, total_count, book_title)
            if is_silent then return end
            closeInitWait()
            if wait_msg then UIManager:close(wait_msg) end

            local progress_text = self.loc:t("fetching_series_context", current_idx, total_count)
            wait_msg = ButtonDialog:new{
                modal = true,
                title = progress_text .. "\n\n" .. book_title .. "\n\n" .. (self.loc:t("fetching_wait") or "This may take a moment.\nTap Cancel to stop."),
                buttons = {{{
                    text = self.loc:t("cancel") or "Cancel",
                    callback = function()
                        is_cancelled = true
                        self:log("XRayPlugin: Series: User tapped Cancel on progress dialog.")
                        if wait_msg then
                            if wait_msg.dismiss_callback then
                                wait_msg.dismiss_callback()
                            end
                            UIManager:close(wait_msg)
                        end
                    end
                }}}
            }
            UIManager:show(wait_msg)
        end

        local function processNextTask(task_idx)
            if is_cancelled then
                self:log("XRayPlugin: Series: fetch series context cancelled by user.")
                return
            end

            if task_idx > total_tasks then
                self:log("XRayPlugin: Series: All series tasks completed. Saving series cache and merging context.")
                if wait_msg then UIManager:close(wait_msg) end
                self.series_manager:saveSeriesCache(slug, cache_data)
                self:mergeSeriesContext(cache_data, series_info)

                if not is_silent then
                    local count = #prior_books
                    local loaded_msg = self.loc:t("series_context_loaded", count)
                    UIManager:show(InfoMessage:new{
                        text = loaded_msg,
                        timeout = 5
                    })
                end
                return
            end

            -- Tasks 1..#books_needing_timeline_summary: summarize local timelines
            if task_idx <= #books_needing_timeline_summary then
                local item = books_needing_timeline_summary[task_idx]
                local current_book = item.book
                self:log("XRayPlugin: Series: Summarizing local chapter events for Book " .. tostring(item.index) .. " (" .. tostring(task_idx) .. "/" .. tostring(total_tasks) .. "): " .. tostring(current_book.title))
                showProgress(task_idx, total_tasks, current_book.title or ("Book " .. tostring(item.index)))

                UIManager:scheduleIn(0.5, function()
                    coroutine.wrap(function()
                        if is_cancelled or self.destroyed or not self.ui or not self.ui.document then return end

                        local event_lines = {}
                        for _, ev in ipairs(current_book.timeline or {}) do
                            if ev.event and ev.event ~= "" then
                                table.insert(event_lines, string.format("[%s] %s", ev.chapter or "Event", ev.event))
                            end
                        end
                        local events_text = table.concat(event_lines, "\n\n")

                        local context = {
                            series_name = series_info.name,
                            index = item.index,
                            events_text = events_text
                        }
                        local prompt = self.ai_helper:createPrompt(current_book.title, current_book.author or author, context, "local_timeline_summary")
                        self.ai_helper:setTrapWidget(wait_msg)
                        local result, err_code, err_msg = self.ai_helper:executeUnifiedRequest(prompt)
                        self.ai_helper:resetTrapWidget()

                        if is_cancelled then return end

                        if result and result.timeline and #result.timeline > 0 then
                            self:log("XRayPlugin: Series: Synthesized full book summary for local Book " .. tostring(item.index))
                            current_book.timeline = result.timeline
                            current_book.timeline_summarized = true
                            cache_data.books[item.index].timeline = result.timeline
                            cache_data.books[item.index].timeline_summarized = true
                            self.series_manager:saveSeriesCache(slug, cache_data)
                        else
                            self:log("XRayPlugin: Series: Local timeline summary AI call skipped/failed (err: " .. tostring(err_msg) .. "). Keeping raw chapter events.")
                        end

                        processNextTask(task_idx + 1)
                    end)()
                end)
                return
            end

            -- Remaining tasks: fetch missing books from AI via series_book_summary
            local missing_idx = task_idx - #books_needing_timeline_summary
            local current_book = missing_books[missing_idx]
            self:log("XRayPlugin: Series: Fetching AI context for book " .. tostring(current_book.index) .. " (" .. tostring(task_idx) .. "/" .. tostring(total_tasks) .. "): " .. tostring(current_book.title))
            showProgress(task_idx, total_tasks, current_book.title)

            UIManager:scheduleIn(0.5, function()
                coroutine.wrap(function()
                    if is_cancelled or self.destroyed or not self.ui or not self.ui.document then return end

                    local context = {
                        series_name = series_info.name,
                        index = current_book.index
                    }
                    local prompt = self.ai_helper:createPrompt(current_book.title, current_book.author or author, context, "series_book_summary")
                    
                    self.ai_helper:setTrapWidget(wait_msg)
                    local result, err_code, err_msg = self.ai_helper:executeUnifiedRequest(prompt)
                    self.ai_helper:resetTrapWidget()

                    if is_cancelled then return end

                    if not result then
                        self:log("XRayPlugin: Series: Failed fetching book summary for " .. tostring(current_book.title) .. ", err_code=" .. tostring(err_code) .. ", err_msg=" .. tostring(err_msg))
                        if wait_msg then UIManager:close(wait_msg) end
                        if not is_silent then
                            local ButtonDialog = require("ui/widget/buttondialog")
                            local err_title, err_text = utils:getFriendlyError(err_code, err_msg, self.loc)
                            local err_box
                            err_box = ButtonDialog:new{
                                modal = true,
                                title = err_title .. "\n\n" .. err_text,
                                text = err_text,
                                buttons = {{{ text = self.loc:t("ok") or "OK", callback = function() if err_box then UIManager:close(err_box) end end }}}
                            }
                            UIManager:show(err_box)
                        end
                        return
                    end

                    self:log("XRayPlugin: Series: Fetched context for " .. tostring(current_book.title) .. ". Characters=" .. tostring(#(result.characters or {})) .. ", locations=" .. tostring(#(result.locations or {})) .. ", terms=" .. tostring(#(result.terms or {})) .. ", timeline=" .. tostring(#(result.timeline or {})))

                    local existing_book = cache_data.books[current_book.index]
                    local book_path = current_book.path or (cache_data.book_paths and cache_data.book_paths[current_book.index]) or (existing_book and existing_book.path)
                    cache_data.books[current_book.index] = {
                        title = current_book.title,
                        author = current_book.author,
                        path = book_path,
                        characters = result.characters or {},
                        locations = result.locations or {},
                        terms = result.terms or {},
                        timeline = result.timeline or {},
                        source = "llm_summary"
                    }
                    if book_path then
                        cache_data.book_paths = cache_data.book_paths or {}
                        cache_data.book_paths[current_book.index] = book_path
                    end
                    -- Save after each book so a later failure or cancel doesn't
                    -- discard the books already fetched; a retry then only
                    -- fetches the ones still missing.
                    self.series_manager:saveSeriesCache(slug, cache_data)

                    processNextTask(task_idx + 1)
                end)()
            end)
        end

        processNextTask(1)
    end)
end


return M
