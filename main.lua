-- KOReader candidate bar enhancement.
-- Enable via zh_CN layout -> "Show character candidates"; the official setting is untouched.

local WidgetContainer = require("ui/widget/container/widgetcontainer")
local UIManager = require("ui/uimanager")
local logger = require("logger")
local Blitbuffer = require("ffi/blitbuffer")
local Font = require("ui/font")
local Size = require("ui/size")
local _ = require("gettext")
local dump = require("dump")
local util = require("util")
local lfs = require("libs/libkoreader-lfs")
local LuaSettings = require("luasettings")
local DataStorage = require("datastorage")

local KEY_SORT = "candidatebar_sorting_enabled"
local KEY_HIST = "candidatebar_history"
local HISTORY_FILE = DataStorage:getSettingsDir().."/candidatebar_history.lua"
local MAX_ENTRIES = 300
local SAVE_DELAY = 30
local COLOR_BLACK = Blitbuffer.COLOR_BLACK or 0
local COLOR_GRAY = Blitbuffer.COLOR_GRAY or COLOR_BLACK
local _TRI_LEFT = "\xE2\x97\x80"   -- ◀
local _TRI_RIGHT = "\xE2\x96\xB6"  -- ▶
local _TRI_DOWN = "\xE2\x96\xBC"   -- ▼
local updating_menu_items = false

local CandidateBar = WidgetContainer:extend{}
local function isEnabled()
    return G_reader_settings:readSetting("candidatebar_enabled") ~= false
end

local function saveEnabled(enabled)
    G_reader_settings:saveSetting("candidatebar_enabled", enabled)
end

local function isSortingEnabled()
    return G_reader_settings:readSetting(KEY_SORT) ~= false
end

local function saveSortingEnabled(enabled)
    G_reader_settings:saveSetting(KEY_SORT, enabled)
end

local cb_settings
local ok, stored = pcall(dofile, HISTORY_FILE)
if ok and type(stored) == "table" and type(stored[KEY_HIST]) == "table" then
    cb_settings = LuaSettings:wrap(stored)
else
    if lfs.attributes(HISTORY_FILE, "mode") == "file" then
        os.remove(HISTORY_FILE)
    end
    cb_settings = LuaSettings:wrap({})
end

-- One 30s throttle task; history_dirty gates the pending write.
local flush_task, history_dirty = nil, false

-- On equal timestamps, evict the lower count first.
local function trimHistory(hist)
    local n = 0
    for word, v in pairs(hist) do
        if type(v) ~= "table" or type(v.count) ~= "number" or type(v.last) ~= "number" then
            hist[word] = nil
        else
            n = n + 1
        end
    end
    while n > MAX_ENTRIES do
        local oldest, oldest_ts, oldest_count
        for word, v in pairs(hist) do
            local better = not oldest
                or v.last < oldest_ts
                or (v.last == oldest_ts and v.count < oldest_count)
            if better then
                oldest, oldest_ts, oldest_count = word, v.last, v.count
            end
        end
        if not oldest then break end
        hist[oldest] = nil
        n = n - 1
    end
end

-- Forward declaration: flushNow's failure path calls markDirty.
local markDirty

local function flushNow()
    if flush_task then
        UIManager:unschedule(flush_task)
        flush_task = nil
    end
    if not history_dirty then return end
    history_dirty = false
    local hist = cb_settings.data[KEY_HIST] or {}
    trimHistory(hist)
    cb_settings.data[KEY_HIST] = hist
    -- writeToFile returns nil+err on failure; it does not throw.
    local ok, written = pcall(util.writeToFile,
        dump(cb_settings.data, nil, true), HISTORY_FILE, true, true, false)
    if not ok or not written then
        history_dirty = true
        markDirty()
    end
end

markDirty = function()
    history_dirty = true
    if not flush_task then
        local task
        task = function()
            if flush_task == task then flush_task = nil end
            flushNow()
        end
        flush_task = task
        UIManager:scheduleIn(SAVE_DELAY, task)
    end
end

local patched = false
local stopped = false
local applyPatch_task = nil
local virtualkeyboard_hooked = false
local current_ime = nil
local original_show_candi_callback = nil
local current_inputbox = nil
local current_keyboard = nil
local code_map = nil
local sorted_codes = {}
local prev_page_key = nil
local next_page_key = nil
local candidate_key_refs = {}
local last_candidate_width_signature = nil
local last_candidate_display_signature = nil
local last_candidate_display_closed = false
local current_pinyin = ""
local current_candidates = nil
local candidate_pages = nil
local _EMPTY_CANDIDATES = {}  -- Shared read-only fallback; callers must not mutate it.
local current_page = 1
local candidate_slot_count = 8
local total_pages = 1
local NAV_KEY_WIDTH = 1.0
local CHARS_PER_SLOT = 2
local pinyin_enabled = false
local original_ime_new = nil
local wrapped_ime_new = nil  -- current_ime and the IME.new wrapper survive stop/init; never nil them.
local original_add_char = nil
local original_del_char = nil
local original_init = nil
local original_set_keyboard_layout = nil
local original_set_layer = nil
local wrapped_add_char = nil
local wrapped_del_char = nil
local wrapped_init = nil
local wrapped_set_keyboard_layout = nil
local wrapped_set_layer = nil
local menu_patched = false
local original_gen_menu_items = nil
local wrapped_gen_menu_items = nil

-- Terminal-style inputs forward keys to the PTY via strike_callback and declare
-- min_buffer_size; skip IME for them. Other strike_callback inputs still need IME.
local function isDirectInputbox(inputbox)
    return inputbox and inputbox.min_buffer_size ~= nil
end

-- A closed display suppresses duplicate dirty calls.
local function resetCandidateDisplayState(closed)
    last_candidate_display_signature = nil
    last_candidate_display_closed = closed or nil
end

local function clearCandidateKeyReferences()
    prev_page_key = nil
    next_page_key = nil
    candidate_key_refs = {}
    last_candidate_width_signature = nil
    resetCandidateDisplayState(false)
end

-- Flash the candidate row only; fall back to the whole keyboard.
local function flashKeyboard(kb)
    if stopped or not kb
        or (type(UIManager.isWidgetShown) == "function" and not UIManager:isWidgetShown(kb)) then
        return
    end
    UIManager:setDirty(kb, function()
        -- Read layout fresh: addKeys rebuilds keys and invalidates cached refs.
        local row = kb.layout and kb.layout[1]
        local first, last = row and row[1], row and row[#row]
        local region
        if row and row._candidatebar and first and last
            and first.dimen and last.dimen
            and not first.dimen:isEmpty() and not last.dimen:isEmpty() then
            region = first.dimen:combine(last.dimen)
        end
        -- Never return nil: a dirty widget with no refresh falls back to a full-screen partial.
        return "flashui", region or kb.dimen
    end)
end

local function updateVirtualKeyText(key, text, fgcolor)
    if not key then
        return false
    end
    local text_widget = key[1] and key[1][1] and key[1][1][1]
    local target_color = fgcolor or COLOR_BLACK
    if key.label == text and text_widget and text_widget.setText
        and text_widget.text == text and text_widget.fgcolor == target_color then
        return false
    end
    key.label = text
    if text_widget and text_widget.setText then
        if not key._pinyin_base_font_name or not key._pinyin_base_font_size then
            local base_face = key.face or text_widget.face
            key._pinyin_base_font_name = base_face and base_face.orig_font or "infont"
            key._pinyin_base_font_size = base_face and (base_face.orig_size or base_face.size) or 16
        end
        local font_name = key._pinyin_base_font_name
        local font_size = key._pinyin_base_font_size
        local max_width = (key.width or 0) - 2 * (key.bordersize or 0) - 2 * Size.padding.small

        text_widget.fgcolor = target_color
        text_widget.max_width = nil
        text_widget.truncate_with_ellipsis = true
        text_widget.text = text
        text_widget.face = Font:getFace(font_name, font_size)
        text_widget._face_adjusted = false
        text_widget:free()

        if max_width > 0 and text_widget:getWidth() > max_width then
            text_widget:setMaxWidth(max_width)
        end
        return true
    end
    return false
end

local function utf8CharCount(text)
    if not text or text == "" then
        return 0
    end
    local _, count = text:gsub("[^\128-\191]", "")
    return count
end

local function cleanCandidateText(candidate)
    if candidate == nil then
        return ""
    end
    local text = tostring(candidate)
    local cleaned = text:gsub("%s+$", "")
    return cleaned
end

local function utf8SubChars(text, n)
    if not text or n <= 0 then
        return ""
    end
    local chars = {}
    local index = 1
    local length = #text
    local count = 0
    while index <= length and count < n do
        local byte = text:byte(index)
        local char_length = 1
        if byte >= 240 then
            char_length = 4
        elseif byte >= 224 then
            char_length = 3
        elseif byte >= 192 then
            char_length = 2
        end
        table.insert(chars, text:sub(index, index + char_length - 1))
        index = index + char_length
        count = count + 1
    end
    return table.concat(chars)
end

local function getCandidateSlots(word)
    local char_count = utf8CharCount(word)
    if char_count <= 0 then
        return 0, char_count
    end
    return math.min(candidate_slot_count, math.ceil(char_count / CHARS_PER_SLOT)), char_count
end

local function displayForSlots(text, slots, char_count)
    local capacity = slots * CHARS_PER_SLOT
    if capacity <= 0 then
        return ""
    end
    char_count = char_count or utf8CharCount(text)
    if char_count <= capacity then
        return text
    end
    return utf8SubChars(text, capacity - 1) .. "…"
end

local function makeCandidateSlot(word, slots, char_count)
    return {
        word = word,
        display = displayForSlots(word, slots, char_count),
        slots = slots,
    }
end

local function padCandidatePage(page)
    while #page < candidate_slot_count do
        table.insert(page, makeCandidateSlot(nil, 0))
    end
    return page
end

local function paginateCandidates(candidates)
    local pages = {}
    local page = {}
    local used = 0

    for _, candidate in ipairs(candidates or {}) do
        local word = cleanCandidateText(candidate)
        local slots, char_count = getCandidateSlots(word)
        if slots > 0 then
            if used + slots <= candidate_slot_count then
                table.insert(page, makeCandidateSlot(word, slots, char_count))
                used = used + slots
            else
                local remaining = candidate_slot_count - used
                if remaining > 0 then
                    -- Preview the boundary word here and show it in full on the next page.
                    table.insert(page, makeCandidateSlot(word, remaining, char_count))
                    used = used + remaining
                end
                table.insert(pages, padCandidatePage(page))
                page = {}
                used = 0
                table.insert(page, makeCandidateSlot(word, slots, char_count))
                used = slots
            end
        end
    end

    if #page > 0 then
        table.insert(pages, padCandidatePage(page))
    end
    return pages
end

local function calculateCandidateWidths(page)
    local widths = {
        [1] = NAV_KEY_WIDTH,
        [10] = NAV_KEY_WIDTH,
    }
    local used = 0
    local last_filled = 0
    for i = 1, candidate_slot_count do
        local slot = page and page[i]
        local slots = slot and slot.slots or 0
        widths[1 + i] = slots
        used = used + slots
        if slots > 0 then
            last_filled = i
        end
    end
    local remaining = candidate_slot_count - used
    if remaining > 0 then
        local blank_index = math.min(last_filled + 1, candidate_slot_count)
        widths[1 + blank_index] = widths[1 + blank_index] + remaining
    end
    return widths
end

local function isCandidateRow(row)
    return row and row._candidatebar == true
end

local function saveCandidateKeyReferences(keyboard)
    if not keyboard or not keyboard.layout or not keyboard.layout[1] then
        clearCandidateKeyReferences()
        return false
    end

    local candidate_row_widgets = keyboard.layout[1]
    -- addKeys drops row-level fields; re-mark the widget row from the layout row.
    if not isCandidateRow(candidate_row_widgets)
        and keyboard.KEYS and isCandidateRow(keyboard.KEYS[1])
        and #candidate_row_widgets == #keyboard.KEYS[1] then
        candidate_row_widgets._candidatebar = true
    end
    if not isCandidateRow(candidate_row_widgets) then
        clearCandidateKeyReferences()
        return false
    end
    if #candidate_row_widgets < 10 then
        clearCandidateKeyReferences()
        return false
    end

    prev_page_key = candidate_row_widgets[1]
    for i = 1, candidate_slot_count do
        candidate_key_refs[i] = candidate_row_widgets[1 + i]
    end
    next_page_key = candidate_row_widgets[10]

    return true
end

local function applyCandidateRowWidths(page_candidates)
    local keyboard_keys = current_keyboard and current_keyboard.KEYS
    if not keyboard_keys or not isCandidateRow(keyboard_keys[1]) then
        return false
    end

    local widths = calculateCandidateWidths(page_candidates)
    local signature_parts = {}
    for i = 1, 10 do
        signature_parts[i] = tostring(widths[i] or 1)
    end
    local signature = table.concat(signature_parts, ",")

    if current_keyboard and current_keyboard.addKeys and signature ~= last_candidate_width_signature then
        last_candidate_width_signature = signature
        for i = 1, 10 do
            if keyboard_keys[1][i] then
                keyboard_keys[1][i].width = widths[i]
            end
        end
        -- Returns true after a rebuild (slot widths changed); callers must flashui.
        current_keyboard:addKeys()
        saveCandidateKeyReferences(current_keyboard)
        resetCandidateDisplayState(false)
        return true
    end

    return false
end

local function clearCandidateState()
    current_candidates = nil
    candidate_pages = nil
    current_page = 1
    total_pages = 1
end

local function resetPinyinState()
    current_pinyin = ""
    clearCandidateState()
end

local function captureIME()
    if current_ime then
        return true
    end
    local ok, IME = pcall(require, "ui/data/keyboardlayouts/generic_ime")
    if not ok or type(IME) ~= "table" or type(IME.new) ~= "function" then
        return false
    end
    if not wrapped_ime_new then
        original_ime_new = IME.new
        wrapped_ime_new = function(self, new_o)
            if stopped then
                return original_ime_new(self, new_o)
            end
            local instance = original_ime_new(self, new_o)
            if instance and instance.switch_char == "→" then
                current_ime = instance
                if not original_show_candi_callback then
                    original_show_candi_callback = instance.show_candi_callback
                end
            end
            return instance
        end
        IME.new = wrapped_ime_new
    end
    if current_ime == nil then
        pcall(require, "ui/data/keyboardlayouts/zh_CN_keyboard")
    end
    return current_ime ~= nil
end

-- Wrap IME.new before layout load so the zh_CN instance is captured.
captureIME()

-- Load zh_pinyin_data without going through the official IME.
local function loadCodeMapDirectly()
    local ok, data = pcall(require, "ui/data/keyboardlayouts/zh_pinyin_data")
    if ok and data and type(data) == "table" then
        code_map = data
        sorted_codes = {}
        for py in pairs(code_map) do
            if type(py) == "string" then
                table.insert(sorted_codes, py)
            end
        end
        table.sort(sorted_codes)
        return true
    end

    logger.warn("candidatebar: Unable to load code map, pinyin features unavailable")
    return false
end

local function lowerBound(codes, prefix)
    local low, high = 1, #codes + 1
    while low < high do
        local middle = math.floor((low + high) / 2)
        if codes[middle] < prefix then
            low = middle + 1
        else
            high = middle
        end
    end
    return low
end

local function getCandidatesFromCodeMap(pinyin)
    if not pinyin or pinyin == "" or not code_map then
        return nil
    end

    local exact_candi = code_map[pinyin]
    if exact_candi then
        local word_list
        if type(exact_candi) == "table" then
            word_list = {}
            for i, w in ipairs(exact_candi) do word_list[i] = w end
        elseif type(exact_candi) == "string" then
            word_list = { exact_candi }
        end
        if word_list and #word_list > 0 then
            return word_list
        end
    end

    local result = {}
    local seen = {}
    local first = lowerBound(sorted_codes, pinyin)
    for i = first, #sorted_codes do
        local py = sorted_codes[i]
        if py:sub(1, #pinyin) ~= pinyin then
            break
        end
        local words = code_map[py]
        local first_word
        if type(words) == "table" then
            first_word = words[1]
        elseif type(words) == "string" then
            first_word = words
        end
        if first_word and not seen[first_word] then
            seen[first_word] = true
            table.insert(result, first_word)
            if #result >= candidate_slot_count * candidate_slot_count then
                break
            end
        end
    end

    return #result > 0 and result or nil
end

local function sortByHistory(candidates)
    if not isSortingEnabled() then return candidates end
    local hist = cb_settings.data[KEY_HIST]
    if not hist then return candidates end
    -- All-zero counts sort back to the original order; skip the alloc and sort.
    local has_count = false
    for i = 1, #candidates do
        local e = hist[candidates[i]]
        if type(e) == "table" and type(e.count) == "number" and e.count > 0 then
            has_count = true
            break
        end
    end
    if not has_count then return candidates end
    local indexed = {}
    for i, word in ipairs(candidates) do
        local e = hist[word]
        indexed[i] = { word = word, index = i,
            count = (type(e) == "table" and e.count) or 0 }
    end
    table.sort(indexed, function(a, b)
        if a.count ~= b.count then return a.count > b.count end
        return a.index < b.index
    end)
    local sorted = {}
    for i, entry in ipairs(indexed) do sorted[i] = entry.word end
    return sorted
end

local function recordSelection(candidate)
    if not isSortingEnabled() then return end
    local hist = cb_settings.data[KEY_HIST] or {}
    local e = hist[candidate]
    if type(e) == "table" and type(e.count) == "number" then
        e.count = e.count + 1
        e.last = os.time()
    else
        hist[candidate] = { count = 1, last = os.time() }
    end
    cb_settings.data[KEY_HIST] = hist
    markDirty()
end

local function updateCandidates()
    if not code_map or current_pinyin == "" then
        clearCandidateState()
        return false
    end

    current_candidates = getCandidatesFromCodeMap(current_pinyin)
    if current_candidates then
        current_candidates = sortByHistory(current_candidates)
    end

    if not current_candidates or #current_candidates == 0 then
        clearCandidateState()
        return false
    end

    candidate_pages = paginateCandidates(current_candidates)
    total_pages = #candidate_pages
    current_page = math.max(1, math.min(current_page, total_pages))

    return true
end

local function getCurrentPageCandidates()
    if not candidate_pages then
        return _EMPTY_CANDIDATES
    end

    return candidate_pages[current_page] or _EMPTY_CANDIDATES
end

local function getCurrentInputbox()
    local inputbox = current_inputbox
    if not inputbox and current_ime then
        inputbox = current_ime._inputbox or current_ime.inputbox
        if inputbox then
            current_inputbox = inputbox
        end
    end
    return inputbox
end

local function rawAddChars(inputbox, chars)
    if not inputbox or not inputbox.addChars then return false end
    local add_chars = inputbox.addChars
    for _, ch in ipairs(util.splitToChars(chars)) do
        if type(add_chars) == "table" and add_chars.raw_method_call then
            add_chars:raw_method_call(ch)
        else
            inputbox:addChars(ch)
        end
    end
    return true
end

local function rawDelChar(inputbox)
    if not inputbox or not inputbox.delChar then
        return false
    end
    local del_char = inputbox.delChar
    if type(del_char) == "table" and del_char.raw_method_call then
        del_char:raw_method_call()
    else
        inputbox:delChar()
    end
    return true
end

local function clearPinyinInput()
    local inputbox = getCurrentInputbox()
    for _ = 1, #current_pinyin do rawDelChar(inputbox) end
    if current_ime and current_ime.clear_stack then current_ime:clear_stack() end
    resetPinyinState()
end

local goToPage
local commitCandidate

local function updateCandidateKeys()
    if not prev_page_key then
        if not current_keyboard or not saveCandidateKeyReferences(current_keyboard) then
            return
        end
    end
    local kb = current_keyboard

    if not pinyin_enabled then
        if last_candidate_display_closed then
            return
        end
        updateVirtualKeyText(prev_page_key, _TRI_LEFT, COLOR_GRAY)
        updateVirtualKeyText(next_page_key, _TRI_RIGHT, COLOR_GRAY)
        prev_page_key.callback = nil
        next_page_key.callback = nil
        for i = 1, candidate_slot_count do
            if candidate_key_refs[i] then
                updateVirtualKeyText(candidate_key_refs[i], "")
                candidate_key_refs[i].callback = nil
            end
        end
        resetCandidateDisplayState(true)
        flashKeyboard(kb)
        return
    end

    local no_input = (current_pinyin == "")

    local page_candidates = getCurrentPageCandidates()
    local rebuilt = applyCandidateRowWidths(page_candidates)

    local display_parts = {}
    local has_content = false
    for i = 1, candidate_slot_count do
        local slot = page_candidates[i]
        local display = slot and slot.display or ""
        local word = slot and slot.word or ""
        if display ~= "" then
            has_content = true
        end
        display_parts[i] = display .. "\2" .. word
    end
    local signature = string.format("%s|%s|%d|%s|%s|%s",
        no_input and "1" or "0",
        has_content and "1" or "0",
        current_page,
        current_page > 1 and "1" or "0",
        current_page < total_pages and "1" or "0",
        table.concat(display_parts, "\1"))

    local display_changed = rebuilt or signature ~= last_candidate_display_signature

    if display_changed then
        if no_input or current_page <= 1 then
            updateVirtualKeyText(prev_page_key, _TRI_LEFT, COLOR_GRAY)
            prev_page_key.callback = nil
        else
            updateVirtualKeyText(prev_page_key, _TRI_LEFT, COLOR_BLACK)
            prev_page_key.callback = function()
                goToPage(-1)
            end
        end

        for i = 1, candidate_slot_count do
            local key = candidate_key_refs[i]
            if key then
                local slot = page_candidates[i]
                if slot and slot.word then
                    local word = slot.word
                    updateVirtualKeyText(key, slot.display, COLOR_BLACK)
                    key.callback = function()
                        commitCandidate(word)
                    end
                else
                    updateVirtualKeyText(key, "")
                    key.callback = nil
                end
            end
        end

        if no_input then
            local ib = kb and kb.inputbox
            local parent = ib and ib.parent
            -- Use the host deny flag; do not reimplement fullscreen logic.
            if parent and parent.deny_keyboard_hiding ~= true then
                -- Read current_keyboard at click time so the callback follows key rebuilds.
                -- Any rebuild that recreates candidate keys must go through
                -- clearCandidateKeyReferences to reset the signature, else this key goes stale.
                updateVirtualKeyText(next_page_key, _TRI_DOWN, COLOR_BLACK)
                next_page_key.callback = function()
                    local cur_kb = current_keyboard
                    if not cur_kb then return end
                    local cur_ib = cur_kb.inputbox
                    local cur_parent = cur_ib and cur_ib.parent
                    if cur_parent and type(cur_parent.onCloseKeyboard) == "function" then
                        cur_parent:onCloseKeyboard()
                    elseif type(cur_kb.hideKeyboard) == "function" then
                        cur_kb:hideKeyboard()
                    end
                end
            else
                updateVirtualKeyText(next_page_key, _TRI_RIGHT, COLOR_GRAY)
                next_page_key.callback = nil
            end
        elseif current_page < total_pages then
            updateVirtualKeyText(next_page_key, _TRI_RIGHT, COLOR_BLACK)
            next_page_key.callback = function()
                goToPage(1)
            end
        else
            updateVirtualKeyText(next_page_key, _TRI_RIGHT, COLOR_GRAY)
            next_page_key.callback = nil
        end
    end

    last_candidate_display_signature = signature
    last_candidate_display_closed = false

    if display_changed then
        flashKeyboard(kb)
    end
end

goToPage = function(delta)
    -- Pinyin is unchanged, so the candidate list and pagination stay valid.
    current_page = math.max(1, math.min(total_pages, current_page + delta))
    updateCandidateKeys()
end

commitCandidate = function(candidate)
    local inputbox = getCurrentInputbox()

    if not inputbox or not inputbox.addChars then
        return false
    end

    for _ = 1, #current_pinyin do
        rawDelChar(inputbox)
    end
    rawAddChars(inputbox, candidate)
    recordSelection(candidate)

    if current_ime and current_ime.clear_stack then
        current_ime:clear_stack()
    end

    resetPinyinState()
    updateCandidateKeys()

    return true
end

local function handleAddChar(key, live_inputbox)
    if not key then
        return pinyin_enabled
    end

    if not pinyin_enabled then
        return false
    end

    if not code_map then
        return false
    end

    if type(key) == "table" then
        if key.key then
            key = key.key
        elseif key.label then
            key = key.label
        else
            return true
        end
    end

    if key == "" then
        return true
    end

    if key >= "a" and key <= "z" then
        local inputbox = live_inputbox or getCurrentInputbox()
        if not inputbox then
            return false
        end
        current_inputbox = inputbox
        current_pinyin = current_pinyin .. key
        rawAddChars(inputbox, key)
        updateCandidates()
        updateCandidateKeys()
        return true
    end

    return false
end

-- Suppress official inline candidates while the custom row is active.
local function setOfficialCandidates(suppressed)
    if not current_ime then
        return
    end
    if not original_show_candi_callback then
        original_show_candi_callback = current_ime.show_candi_callback
    end
    current_ime.show_candi_callback = suppressed
        and function() return false end
        or original_show_candi_callback
end

local function configureCandidateRow(candidate_row, widths)
    for i = 1, candidate_slot_count + 2 do
        candidate_row[i] = candidate_row[i] or {}
        candidate_row[i].label = i == 1 and _TRI_LEFT or (i == candidate_slot_count + 2 and _TRI_RIGHT or "")
        candidate_row[i].key = ""
        candidate_row[i].width = widths[i]
    end
end

local function addCandidateRowToKeyboardLayout()
    local keyboard = require("ui/data/keyboardlayouts/zh_CN_keyboard")
    if not keyboard or not keyboard.keys then
        return false
    end

    local initial_widths = calculateCandidateWidths({})
    if isCandidateRow(keyboard.keys[1]) then
        configureCandidateRow(keyboard.keys[1], initial_widths)
        return true
    end

    local candidate_row = { _candidatebar = true }
    configureCandidateRow(candidate_row, initial_widths)

    table.insert(keyboard.keys, 1, candidate_row)

    return true
end

local function removeCandidateRowFromKeyboardLayout()
    local keyboard = require("ui/data/keyboardlayouts/zh_CN_keyboard")
    if not keyboard or not keyboard.keys then return false end
    for i, row in ipairs(keyboard.keys) do
        if isCandidateRow(row) then
            table.remove(keyboard.keys, i)
            return true
        end
    end
    return false
end

local function refreshCandidateRow()
    local keyboard = require("ui/data/keyboardlayouts/zh_CN_keyboard")
    if not keyboard or not keyboard.keys then
        return false
    end
    local has_row = isCandidateRow(keyboard.keys[1])
    if pinyin_enabled and not has_row then
        addCandidateRowToKeyboardLayout()
    elseif not pinyin_enabled and has_row then
        removeCandidateRowFromKeyboardLayout()
    else
        return false
    end
    if current_keyboard and current_keyboard.addKeys then
        current_keyboard:addKeys()
        if pinyin_enabled then
            saveCandidateKeyReferences(current_keyboard)
        else
            clearCandidateKeyReferences()
        end
        resetCandidateDisplayState(false)
        local kb = current_keyboard
        flashKeyboard(kb)
    end
    return true
end

local function enablePinyinFeatures()
    if stopped then
        return
    end
    setOfficialCandidates(true)
    if pinyin_enabled then
        return
    end
    pinyin_enabled = true
    resetPinyinState()
    if current_ime and current_ime.clear_stack then
        current_ime:clear_stack()
    end
    refreshCandidateRow()
    updateCandidateKeys()
end

local function disablePinyinFeatures()
    setOfficialCandidates(false)
    if not pinyin_enabled then
        refreshCandidateRow()
        clearCandidateKeyReferences()
        return
    end
    pinyin_enabled = false
    resetPinyinState()
    refreshCandidateRow()
end

local function syncPinyinState(layout)
    if layout == "zh_CN" and isEnabled() then
        enablePinyinFeatures()
    else
        disablePinyinFeatures()
    end
end

local function hookVirtualKeyboard()
    if virtualkeyboard_hooked then
        return true
    end
    if stopped then
        return false
    end

    loadCodeMapDirectly()

    captureIME()

    local VirtualKeyboard = require("ui/widget/virtualkeyboard")
    if not VirtualKeyboard then
        logger.warn("candidatebar: VirtualKeyboard not found")
        return false
    end

    original_add_char = VirtualKeyboard.addChar
    original_del_char = VirtualKeyboard.delChar
    original_init = VirtualKeyboard.init
    original_set_keyboard_layout = VirtualKeyboard.setKeyboardLayout
    original_set_layer = VirtualKeyboard.setLayer

    wrapped_add_char = function(self, key)
        if stopped then
            return original_add_char(self, key)
        end
        if isDirectInputbox(self.inputbox) then
            return original_add_char(self, key)
        end

        local k = type(key) == "table" and (key.key or key.label) or key
        if pinyin_enabled and (k == " " or k == "\n") then
            local first = getCurrentPageCandidates()[1]
            if first and first.word and first.word ~= "" then
                commitCandidate(first.word)
                return true
            end
            if k == " " then return true end
            if current_pinyin ~= "" then
                clearPinyinInput()
                updateCandidateKeys()
            end
            return original_add_char(self, key)
        end

        if not handleAddChar(key, self.inputbox) then
            if pinyin_enabled and current_pinyin ~= "" then
                clearPinyinInput()
            end
            original_add_char(self, key)
            if pinyin_enabled then updateCandidateKeys() end
        end
    end

    wrapped_del_char = function(self)
        if stopped then
            return original_del_char(self)
        end
        if isDirectInputbox(self.inputbox) then
            return original_del_char(self)
        end
        if pinyin_enabled and #current_pinyin > 0 then
            local inputbox = getCurrentInputbox()
            current_pinyin = current_pinyin:sub(1, -2)
            if inputbox then
                rawDelChar(inputbox)
            else
                original_del_char(self)
            end
            updateCandidates()
            updateCandidateKeys()
            return
        else
            original_del_char(self)
        end
    end

    wrapped_set_keyboard_layout = function(self, layout, ...)
        if stopped then return original_set_keyboard_layout(self, layout, ...) end
        if isDirectInputbox(self.inputbox) then
            return original_set_keyboard_layout(self, layout, ...)
        end
        original_set_keyboard_layout(self, layout, ...)
        syncPinyinState(layout)
    end

    wrapped_set_layer = function(self, key)
        if stopped then return original_set_layer(self, key) end
        original_set_layer(self, key)
        clearCandidateKeyReferences()
        if pinyin_enabled and saveCandidateKeyReferences(self) then
            updateCandidateKeys()
        end
    end

    wrapped_init = function(self, ...)
        if stopped then
            return original_init(self, ...)
        end
        local direct_input = isDirectInputbox(self.inputbox)
        if direct_input or not isEnabled() then
            removeCandidateRowFromKeyboardLayout()
        else
            addCandidateRowToKeyboardLayout()
        end

        -- Direct inputs use addChars as a PTY transport; the built-in IME wrapper spins
        -- BusyBox ash on its prompt, so drop wrapInputBox while keeping the layout.
        local keyboard
        local wrap_inputbox
        if direct_input then
            local lang = self:getKeyboardLayout()
            local keyboard_layout = self.lang_to_keyboard_layout[lang]
                or self.lang_to_keyboard_layout.en
            keyboard = require("ui/data/keyboardlayouts/" .. keyboard_layout)
            wrap_inputbox = keyboard.wrapInputBox
            keyboard.wrapInputBox = nil
        end

        local init_result = { pcall(original_init, self, ...) }

        if keyboard then
            keyboard.wrapInputBox = wrap_inputbox
        end
        if not init_result[1] then
            error(init_result[2])
        end

        current_keyboard = self
        if self.inputbox then
            current_inputbox = self.inputbox
            if current_ime and not direct_input then
                current_ime._inputbox = self.inputbox
            end
        end

        if direct_input then
            clearCandidateKeyReferences()
            setOfficialCandidates(false)
            pinyin_enabled = false
            resetPinyinState()
            return
        end

        -- addKeys() creates fresh VirtualKeys; clear cached refs so the row is reapplied.
        clearCandidateKeyReferences()
        saveCandidateKeyReferences(self)
        syncPinyinState(self:getKeyboardLayout())
        if pinyin_enabled then
            updateCandidateKeys()
        end
    end

    VirtualKeyboard.addChar = wrapped_add_char
    VirtualKeyboard.delChar = wrapped_del_char
    VirtualKeyboard.setKeyboardLayout = wrapped_set_keyboard_layout
    VirtualKeyboard.setLayer = wrapped_set_layer
    VirtualKeyboard.init = wrapped_init

    virtualkeyboard_hooked = true
    return true
end

local function unhookVirtualKeyboard()
    if not virtualkeyboard_hooked then
        return
    end
    local ok, VirtualKeyboard = pcall(require, "ui/widget/virtualkeyboard")
    if ok and type(VirtualKeyboard) == "table" then
        if VirtualKeyboard.addChar == wrapped_add_char then
            VirtualKeyboard.addChar = original_add_char
        end
        if VirtualKeyboard.delChar == wrapped_del_char then
            VirtualKeyboard.delChar = original_del_char
        end
        if VirtualKeyboard.setKeyboardLayout == wrapped_set_keyboard_layout then
            VirtualKeyboard.setKeyboardLayout = original_set_keyboard_layout
        end
        if VirtualKeyboard.setLayer == wrapped_set_layer then
            VirtualKeyboard.setLayer = original_set_layer
        end
        if VirtualKeyboard.init == wrapped_init then
            VirtualKeyboard.init = original_init
        end
    end
    virtualkeyboard_hooked = false
    original_add_char = nil
    original_del_char = nil
    original_init = nil
    original_set_keyboard_layout = nil
    original_set_layer = nil
    wrapped_add_char = nil
    wrapped_del_char = nil
    wrapped_init = nil
    wrapped_set_keyboard_layout = nil
    wrapped_set_layer = nil
end

local function applyPatch()
    if stopped or patched then
        return
    end
    pinyin_enabled = isEnabled()
    if hookVirtualKeyboard() then
        patched = true
    else
        pinyin_enabled = false
        logger.warn("candidatebar: Patch installation failed")
    end
end

local function stopRuntime()
    setOfficialCandidates(false)
    if patched then
        disablePinyinFeatures()
    end
    unhookVirtualKeyboard()
    patched = false
    pinyin_enabled = false
    resetPinyinState()
    clearCandidateKeyReferences()
    original_show_candi_callback = nil
    current_inputbox = nil
    current_keyboard = nil
    code_map = nil
    sorted_codes = {}
    if applyPatch_task then
        UIManager:unschedule(applyPatch_task)
        applyPatch_task = nil
    end
    -- Flush before dropping the timer so dirty history survives.
    flushNow()
    if flush_task then
        UIManager:unschedule(flush_task)
        flush_task = nil
    end
end

local function setEnabled(enabled)
    saveEnabled(enabled)
    if stopped or not patched then
        return
    end
    if enabled then
        enablePinyinFeatures()
    else
        disablePinyinFeatures()
    end
end

-- Override only checked_func/callback; keep the official menu text untouched.
local function installMenuPatch()
    local ok, layout = pcall(require, "ui/data/keyboardlayouts/zh_CN_keyboard")
    if not ok or type(layout) ~= "table" or type(layout.genMenuItems) ~= "function" then
        return false
    end
    if menu_patched then
        return true
    end

    original_gen_menu_items = layout.genMenuItems
    wrapped_gen_menu_items = function(self, ...)
        local items = original_gen_menu_items(self, ...)
        if type(items) ~= "table" then return items end
        local target_index
        for i = 1, #items do
            local item = items[i]
            if type(item) == "table" and item.text == _("Show character candidates") then
                target_index = i
                item.checked_func = function() return isEnabled() end
                item.callback = function(touchmenu_instance)
                    setEnabled(not isEnabled())
                    if touchmenu_instance and type(touchmenu_instance.updateItems) == "function"
                        and not updating_menu_items then
                        updating_menu_items = true
                        touchmenu_instance:updateItems()
                        updating_menu_items = false
                    end
                end
            end
        end
        if target_index then
            table.insert(items, target_index + 1, {
                text = _("Dynamic Sorting"),
                checked_func = function() return isSortingEnabled() end,
                enabled_func = function() return isEnabled() end,
                callback = function(touchmenu_instance)
                    saveSortingEnabled(not isSortingEnabled())
                    if pinyin_enabled then
                        current_page = 1
                        updateCandidates()
                        updateCandidateKeys()
                    end
                    if touchmenu_instance and type(touchmenu_instance.updateItems) == "function"
                        and not updating_menu_items then
                        updating_menu_items = true
                        touchmenu_instance:updateItems()
                        updating_menu_items = false
                    end
                end,
            })
        end
        return items
    end

    layout.genMenuItems = wrapped_gen_menu_items
    menu_patched = true
    return true
end

local function restoreMenuPatch()
    if not menu_patched then
        return
    end
    local ok, layout = pcall(require, "ui/data/keyboardlayouts/zh_CN_keyboard")
    if ok and type(layout) == "table" and layout.genMenuItems == wrapped_gen_menu_items then
        layout.genMenuItems = original_gen_menu_items
    end
    menu_patched = false
    original_gen_menu_items = nil
    wrapped_gen_menu_items = nil
end

function CandidateBar:init()
    stopped = false
    captureIME()
    installMenuPatch()

    if G_reader_settings:readSetting("candidatebar_enabled") == nil then
        G_reader_settings:saveSetting("candidatebar_enabled", true)
    end

    applyPatch_task = function()
        if stopped then
            return
        end
        local ok, err = pcall(applyPatch)
        if not ok then
            logger.warn("candidatebar: Patch installation error:", err)
        end
        applyPatch_task = nil
    end
    UIManager:scheduleIn(1.5, applyPatch_task)
end

function CandidateBar:onFlushSettings()
    flushNow()
end

function CandidateBar:stopPlugin()
    stopped = true
    flushNow()
    restoreMenuPatch()
    stopRuntime()
end

return CandidateBar
