--[[
    xray_wiki_ui.lua
    Streamlined UI settings menu, status viewer, and Stage-2 re-analysis trigger for
    the pure Wiki-First Karpathy LLM-Wiki engine.
    Follows X-Ray UI Style Guide (no emojis, no spaces around slashes, ButtonDialog for confirmations,
    lazy widget requires).
--]]

local plugin_path = ((...) or ""):match("(.-)[^%.]+$") or ""
local UIManager = require("ui/uimanager")
local WikiStore = require(plugin_path .. "xray_wiki_store")

local M = {}

local DEFAULT_CONCURRENCY = 3
local MIN_CONCURRENCY = 1
local MAX_CONCURRENCY = 16

local function getConfiguredConcurrency(self)
    if self.getWikiConcurrency then
        return self:getWikiConcurrency(true)
    end
    local val = tonumber(self.ai_helper and self.ai_helper.settings and self.ai_helper.settings.llm_wiki_concurrency)
    if not val then return DEFAULT_CONCURRENCY end
    val = math.floor(val)
    if val < MIN_CONCURRENCY then return MIN_CONCURRENCY end
    if val > MAX_CONCURRENCY then return MAX_CONCURRENCY end
    return val
end

function M:showWikiConcurrencySelector()
    local ButtonDialog = require("ui/widget/buttondialog")
    local InfoMessage = require("ui/widget/infomessage")
    local current = getConfiguredConcurrency(self)
    local default_tag = (self.loc and self.loc:t("wiki_concurrency_default_tag")) or "Default"

    local function saveValue(val)
        local n = tonumber(val)
        if not n or math.floor(n) ~= n or n < MIN_CONCURRENCY or n > MAX_CONCURRENCY then
            local err_fmt = (self.loc and self.loc:t("wiki_concurrency_invalid")) or "Please enter an integer between %d and %d."
            UIManager:show(InfoMessage:new{
                text = string.format(err_fmt, MIN_CONCURRENCY, MAX_CONCURRENCY),
                timeout = 3,
            })
            return false
        end
        if self.ai_helper and self.ai_helper.saveSettings then
            self.ai_helper:saveSettings({ llm_wiki_concurrency = n })
        elseif self.ai_helper and self.ai_helper.settings then
            self.ai_helper.settings.llm_wiki_concurrency = n
        end
        local saved_fmt = (self.loc and self.loc:t("wiki_concurrency_saved")) or "Parallel chunk workers set to %d."
        UIManager:show(InfoMessage:new{
            text = string.format(saved_fmt, n),
            timeout = 2,
        })
        return true
    end

    local function openCustomInput()
        local InputDialog = require("ui/widget/inputdialog")
        local input_dlg
        input_dlg = InputDialog:new{
            title = (self.loc and self.loc:t("wiki_concurrency_custom_title")) or "Custom Parallel Workers (1-16)",
            input = tostring(current),
            input_type = "number",
            description = (self.loc and self.loc:t("wiki_concurrency_custom_desc")) or "Number of chunks analyzed in parallel per wave. Higher values are faster but may hit API rate limits.",
            buttons = {
                {
                    {
                        text = (self.loc and self.loc:t("cancel")) or "Cancel",
                        callback = function()
                            UIManager:close(input_dlg)
                        end,
                    },
                    {
                        text = (self.loc and self.loc:t("save")) or "Save",
                        is_enter_default = true,
                        callback = function()
                            local raw = input_dlg:getInputText()
                            if saveValue(raw) then
                                UIManager:close(input_dlg)
                            end
                        end,
                    },
                },
            },
        }
        UIManager:show(input_dlg)
        if input_dlg.onShowKeyboard then
            input_dlg:onShowKeyboard()
        end
    end

    local dlg
    local function makePresetBtn(n)
        local label = (n == DEFAULT_CONCURRENCY)
            and string.format("%d (%s)", n, default_tag)
            or tostring(n)
        if current == n then
            label = "● " .. label
        end
        return {
            text = label,
            callback = function()
                UIManager:close(dlg)
                saveValue(n)
            end,
        }
    end

    local title_fmt = (self.loc and self.loc:t("wiki_concurrency_dialog_title"))
        or "Parallel Chunk Workers (Current: %d)\nRuns multiple chunks in parallel per wave, then writes Wiki updates in chapter order."

    dlg = ButtonDialog:new{
        modal = true,
        title = string.format(title_fmt, current),
        buttons = {
            {
                makePresetBtn(1),
                makePresetBtn(2),
                makePresetBtn(3),
            },
            {
                makePresetBtn(4),
                makePresetBtn(6),
                makePresetBtn(8),
            },
            {
                {
                    text = (self.loc and self.loc:t("wiki_concurrency_custom_btn")) or "Custom...",
                    callback = function()
                        UIManager:close(dlg)
                        openCustomInput()
                    end,
                },
                {
                    text = (self.loc and self.loc:t("close")) or "Close",
                    callback = function()
                        UIManager:close(dlg)
                    end,
                },
            },
        },
    }
    UIManager:show(dlg)
end

function M:showWikiFilePreview(title, content)
    local TextViewer = require("ui/widget/textviewer")
    local empty_msg = (self.loc and self.loc:t("wiki_file_empty")) or "(File is empty or has not been generated yet.)"
    local text = (content and #content > 0) and content or empty_msg
    UIManager:show(TextViewer:new{
        title = title or "LLM-Wiki",
        text = text,
        text_type = "book_info",
    })
end

-- Re-run Stage 2 ONLY: analyze Characters, Plot, Timeline, Locations & Terms strictly from existing .sdr/xray_wiki/
function M:triggerManualWikiAnalysis()
    local InfoMessage = require("ui/widget/infomessage")
    if not self.ai_helper or not self.ai_helper:hasApiKey() then
        UIManager:show(InfoMessage:new{
            text = (self.loc and self.loc:t("wiki_err_no_api_key")) or "Please configure an AI API key first.",
            timeout = 4,
        })
        return
    end
    local stats = self.getWikiStats and self:getWikiStats() or { exists = false }
    if not stats.exists or ((stats.ingested_chunks or 0) == 0 and (stats.note_pages or 0) == 0) then
        UIManager:show(InfoMessage:new{
            text = (self.loc and self.loc:t("wiki_no_data_for_synthesis")) or "No LLM-Wiki has been built for this book yet. Run Fetch X-Ray Data or Pre-generate Entire Book first to build the Wiki.",
            timeout = 5,
        })
        return
    end
    if self.is_wiki_scan_active or self.is_sequential_scan_active then
        UIManager:show(InfoMessage:new{
            text = (self.loc and self.loc:t("wiki_scan_already_running")) or "An X-Ray/Wiki scan is already running. Please wait for it to finish.",
            timeout = 4,
        })
        return
    end

    local wait_msg = InfoMessage:new{
        text = (self.loc and self.loc:t("wiki_synthesis_running")) or "Stage 2/2: Analyzing Characters/Plot/Timeline/Locations/Terms from LLM-Wiki…",
    }
    UIManager:show(wait_msg)
    UIManager:forceRePaint()

    self:analyzeFromWiki({ is_manual = true }, function(ok, res_or_err)
        pcall(function() UIManager:close(wait_msg) end)
        if ok and type(res_or_err) == "table" then
            local fmt = (self.loc and self.loc:t("wiki_synthesis_done")) or "Wiki analysis complete.\nMerged duplicates: %d\nCharacters: %d\nPlot arcs: %d"
            local msg = string.format(fmt, res_or_err.merges or 0, res_or_err.characters or 0, res_or_err.arcs or 0)
            UIManager:show(InfoMessage:new{ text = msg, timeout = 5 })
        else
            local prefix = (self.loc and self.loc:t("wiki_synthesis_failed")) or "Wiki analysis failed: "
            UIManager:show(InfoMessage:new{
                text = prefix .. tostring(res_or_err or "unknown error"),
                timeout = 5,
            })
        end
    end)
end

M.triggerManualWikiSynthesis = M.triggerManualWikiAnalysis

function M:confirmResetBookWiki()
    local ButtonDialog = require("ui/widget/buttondialog")
    local InfoMessage = require("ui/widget/infomessage")
    local wiki_dir = self.getBookWikiDir and self:getBookWikiDir()
    if not wiki_dir then return end

    local dlg
    dlg = ButtonDialog:new{
        modal = true,
        title = (self.loc and self.loc:t("wiki_reset_confirm")) or "Reset the LLM-Wiki knowledge base and X-Ray cache for this book? The next scan will rebuild the Wiki from scratch.",
        buttons = {
            {
                {
                    text = (self.loc and self.loc:t("cancel")) or "Cancel",
                    callback = function()
                        UIManager:close(dlg)
                    end,
                },
                {
                    text = (self.loc and self.loc:t("wiki_reset_ok")) or "Reset Wiki",
                    is_enter_default = true,
                    callback = function()
                        UIManager:close(dlg)
                        if self.cancelWikiScan then
                            self:cancelWikiScan("user reset")
                        end
                        WikiStore.clearWiki(wiki_dir, true)
                        if self.ui and self.ui.document and self.ui.document.file and self.cache_manager then
                            pcall(function() self.cache_manager:clearCache(self.ui.document.file) end)
                        end
                        if self._clearAIData then
                            pcall(function() self:_clearAIData() end)
                        end
                        UIManager:show(InfoMessage:new{
                            text = (self.loc and self.loc:t("wiki_reset_done")) or "Book LLM-Wiki and X-Ray data have been cleared.",
                            timeout = 3,
                        })
                    end,
                },
            },
        },
    }
    UIManager:show(dlg)
end

function M:showWikiStatusDialog()
    local ButtonDialog = require("ui/widget/buttondialog")
    local wiki_dir = self.getBookWikiDir and self:getBookWikiDir()
    local stats = self.getWikiStats and self:getWikiStats() or { exists = false }
    local never_lbl = (self.loc and self.loc:t("wiki_never")) or "Never"
    local last_analyzed = stats.last_analyzed_at and os.date("%Y-%m-%d %H:%M", stats.last_analyzed_at) or never_lbl

    local status_lines = {
        (self.loc and self.loc:t("wiki_status_title")) or "LLM-Wiki Knowledge Base",
        "",
        string.format("%s: %d/%d | %s: %d",
            (self.loc and self.loc:t("wiki_status_chunks")) or "Built Chunks",
            stats.ingested_chunks or 0, stats.total_chunks or 0,
            (self.loc and self.loc:t("wiki_status_notes")) or "Wiki Notes",
            stats.note_pages or 0),
        string.format("%s: %d | %s: %d | %s: %d | %s: %d",
            (self.loc and self.loc:t("menu_characters")) or "Characters", stats.characters or 0,
            (self.loc and self.loc:t("menu_locations")) or "Locations", stats.locations or 0,
            (self.loc and self.loc:t("menu_terms")) or "Glossary", stats.terms or 0,
            (self.loc and self.loc:t("menu_timeline")) or "Timeline", stats.timeline or 0),
        string.format("%s: %d | %s: %d | %s: %s",
            (self.loc and self.loc:t("wiki_status_arcs")) or "Plot Arcs", stats.plot_arcs or 0,
            (self.loc and self.loc:t("menu_wiki_concurrency")) or "Parallel Workers", getConfiguredConcurrency(self),
            (self.loc and self.loc:t("wiki_status_last_synth")) or "Last Wiki Analysis", tostring(last_analyzed)),
        "",
        string.format("%s: %s", (self.loc and self.loc:t("wiki_status_path")) or "Directory", tostring(wiki_dir or "N/A")),
    }

    local dlg
    dlg = ButtonDialog:new{
        title = table.concat(status_lines, "\n"),
        buttons = {
            {
                {
                    text = (self.loc and self.loc:t("wiki_view_index")) or "View index.md",
                    callback = function()
                        UIManager:close(dlg)
                        self:showWikiFilePreview("index.md", wiki_dir and WikiStore.readIndex(wiki_dir))
                    end,
                },
                {
                    text = (self.loc and self.loc:t("wiki_view_log")) or "View log.md",
                    callback = function()
                        UIManager:close(dlg)
                        self:showWikiFilePreview("log.md", wiki_dir and WikiStore.readLog(wiki_dir))
                    end,
                },
            },
            {
                {
                    text = (self.loc and self.loc:t("wiki_run_synthesis_now")) or "Re-analyze from Wiki",
                    callback = function()
                        UIManager:close(dlg)
                        self:triggerManualWikiAnalysis()
                    end,
                },
                {
                    text = (self.loc and self.loc:t("close")) or "Close",
                    callback = function()
                        UIManager:close(dlg)
                    end,
                },
            },
        },
    }
    UIManager:show(dlg)
end

function M:getWikiSettingsMenu()
    return {
        {
            text_func = function()
                local label = (self.loc and self.loc:t("menu_wiki_concurrency")) or "Parallel Chunk Workers"
                return string.format("%s (%d)", label, getConfiguredConcurrency(self))
            end,
            keep_menu_open = true,
            callback = function()
                self:showWikiConcurrencySelector()
            end,
        },
        {
            text = (self.loc and self.loc:t("menu_wiki_secondary_ingest")) or "Use Secondary Model for Wiki Chunk Building",
            checked_func = function()
                return self.ai_helper and self.ai_helper.settings and self.ai_helper.settings.llm_wiki_secondary_ingest == true
            end,
            callback = function()
                if self.ai_helper and self.ai_helper.settings then
                    local cur = self.ai_helper.settings.llm_wiki_secondary_ingest == true
                    self.ai_helper:saveSettings({ llm_wiki_secondary_ingest = not cur })
                end
            end,
            separator = true,
        },
        {
            text = (self.loc and self.loc:t("menu_wiki_run_synthesis")) or "Re-analyze X-Ray from Current Wiki",
            keep_menu_open = true,
            callback = function()
                self:triggerManualWikiAnalysis()
            end,
        },
        {
            text = (self.loc and self.loc:t("menu_wiki_status")) or "View Book Wiki Status/Files",
            keep_menu_open = true,
            callback = function()
                self:showWikiStatusDialog()
            end,
            separator = true,
        },
        {
            text = (self.loc and self.loc:t("menu_wiki_reset")) or "Reset Current Book Wiki/X-Ray",
            keep_menu_open = true,
            callback = function()
                self:confirmResetBookWiki()
            end,
        },
    }
end

return M
