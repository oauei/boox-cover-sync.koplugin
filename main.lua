-- main.lua
-- Boox / Android Screensaver Cover Sync plugin.

local WidgetContainer = require("ui/widget/container/widgetcontainer")
local DataStorage = require("datastorage")
local LuaSettings = require("luasettings")
local UIManager = require("ui/uimanager")
local InputDialog = require("ui/widget/inputdialog")
local Notification = require("ui/widget/notification")
local logger = require("logger")
local _ = require("gettext")

-- Hoisted optional modules
local ok_dev, Device = pcall(require, "device")
local ok_u, util = pcall(require, "util")
local ok_fu, ffiutil = pcall(require, "ffi/util")
local ok_lfs, lfs = pcall(require, "libs/libkoreader-lfs")
local ok_ds, DocSettings = pcall(require, "docsettings")

local BooxCoverSync = WidgetContainer:extend{
    name = "boox_cover_sync",
    is_doc_only = false,
}

local function copy_file(src, dst)
    if not src or not dst or src == "" or dst == "" then return false end
    if src == dst then return true end

    if not (ok_u and util) then ok_u, util = pcall(require, "util") end
    if ok_u and util and util.makePath then
        local dest_dir = dst:match("^(.*)/[^/]+$")
        if dest_dir then util.makePath(dest_dir .. "/") end
    end

    local ok_fu, ffiutil = pcall(require, "ffi/util")
    if ok_fu and ffiutil and ffiutil.copyFile then
        local ok, res = pcall(ffiutil.copyFile, src, dst)
        if ok and res then return true end
    end

    local rf = io.open(src, "rb")
    if not rf then return false end
    local wf = io.open(dst, "wb")
    if not wf then
        rf:close()
        return false
    end
    while true do
        local chunk = rf:read(65536)
        if not chunk then break end
        wf:write(chunk)
    end
    wf:flush()
    rf:close()
    wf:close()
    return true
end

local _dir_cover_cache = {}

local function getDirectoryCover(filepath)
    if type(filepath) ~= "string" or filepath == "" then return nil end
    local dir = filepath:match("^(.*)/[^/]+$")
    if not dir or dir == "" then return nil end

    if _dir_cover_cache[dir] ~= nil then
        return _dir_cover_cache[dir] or nil
    end

    local ok_lfs, lfs = pcall(require, "libs/libkoreader-lfs")
    local candidates = { ".cover.jpg", ".cover.png", ".cover.webp", ".cover", "cover.jpg", "cover.png", "folder.jpg" }
    for _, name in ipairs(candidates) do
        local p = dir .. "/" .. name
        if ok_lfs and lfs and lfs.attributes(p, "mode") == "file" then
            _dir_cover_cache[dir] = p
            return p
        else
            local f = io.open(p, "rb")
            if f then
                f:close()
                _dir_cover_cache[dir] = p
                return p
            end
        end
    end
    _dir_cover_cache[dir] = false
    return nil
end

local function isMangaDocument(document, filepath)
    local ok_b, Bridge = pcall(require, "lib/bridge_menu_patch")
    if ok_b and Bridge and Bridge.isMangaDocument then
        return Bridge.isMangaDocument(document, filepath)
    end
    if type(filepath) ~= "string" then return false end
    local lower = filepath:lower()
    if lower:match("%.cbz$") or lower:match("%.cbr$") or lower:match("%.zip$") or lower:match("%.rar$") then
        return true
    end
    if lower:match("%.epub$") or lower:match("%.mobi$") or lower:match("%.azw3?$")
        or lower:match("%.fb2$") or lower:match("%.txt$") or lower:match("%.html?$") then
        return false
    end
    if lower:match("%.pdf$") then
        if document and document.getPageText then
            local text = document:getPageText(1) or ""
            local _, count = text:gsub("%S+", "")
            return count <= 20
        end
        return false
    end
    return false
end

function BooxCoverSync:loadSettings()
    local path = DataStorage:getSettingsDir() .. "/boox_cover_sync.lua"
    self.settings_file = LuaSettings:open(path)
    if not (ok_dev and Device) then ok_dev, Device = pcall(require, "device") end
    local is_android = ok_dev and Device and Device.isAndroid and Device:isAndroid() or false

    self.enabled = self.settings_file:readSetting("enabled", is_android)
    self.screensaver_path = self.settings_file:readSetting(
        "screensaver_path",
        "/sdcard/Pictures/Screensaver/koreaderCover.png"
    )
    self.fallback_path = self.settings_file:readSetting(
        "fallback_path",
        "/sdcard/Pictures/Screensaver/fallback.png"
    )
    self._fallback_active = false
    self._pending_fallback_timer = nil
    self._last_applied_cover = nil
end

function BooxCoverSync:saveSettings()
    if not self.settings_file then return end
    self.settings_file:saveSetting("enabled", self.enabled)
    self.settings_file:saveSetting("screensaver_path", self.screensaver_path)
    self.settings_file:saveSetting("fallback_path", self.fallback_path)
    self.settings_file:flush()
end

local function isPermittedScreensaverPath(p)
    if not p or type(p) ~= "string" or p == "" then return false end
    if p:find("%z") or p:find("%.%.") or p:lower():find("%%2e%%2e") then
        return false
    end
    -- Must not target sensitive system or settings paths
    if p:find("^/dev/") or p:find("^/proc/") or p:find("^/sys/") or p:find("^/etc/")
        or p:find("^/system/") or p:find("/data/data/") or p:find("settings/reader%.lua") or p:find("/%.sdr/") then
        return false
    end
    -- Permitted: Screensaver / screensavers directories, or standard test tmp locations
    if p:find("/[Ss]creensavers?/") or p:find("^/sdcard/Pictures/") or p:find("^/tmp/") then
        return true
    end
    -- Fallback: allow if ending in standard image extensions and inside /sdcard or tmp
    if (p:find("^/sdcard/") or p:find("^/tmp/")) and (p:find("%.png$") or p:find("%.jpe?g$")) then
        return true
    end
    return false
end
BooxCoverSync.isPermittedScreensaverPath = isPermittedScreensaverPath

function BooxCoverSync:applyBookCover(filepath)
    if self._pending_fallback_timer then
        UIManager:unschedule(self._pending_fallback_timer)
        self._pending_fallback_timer = nil
    end

    if not self.enabled then return end
    if not (ok_dev and Device) then ok_dev, Device = pcall(require, "device") end
    if not (ok_dev and Device and Device.isAndroid and Device:isAndroid()) then
        return
    end

    local ui = self.ui
    filepath = filepath or (ui and ui.document and ui.document.file)
    if not filepath then return end

    local dest = self.screensaver_path or "/sdcard/Pictures/Screensaver/koreaderCover.png"
    if not isPermittedScreensaverPath(dest) then
        dest = "/sdcard/Pictures/Screensaver/koreaderCover.png"
    end
    if not (ok_u and util) then ok_u, util = pcall(require, "util") end
    if ok_u and util and util.makePath then
        local dest_dir = dest:match("^(.*)/[^/]+$")
        if dest_dir then util.makePath(dest_dir .. "/") end
    end

    -- 1. For Manga entries, prefer the series cover from the chapter directory (.cover.jpg)
    local is_manga = isMangaDocument(ui and ui.document, filepath)
    if is_manga then
        local series_cover = getDirectoryCover(filepath)
        if series_cover then
            if self._last_applied_cover == series_cover then
                self._fallback_active = false
                return
            end
            if copy_file(series_cover, dest) then
                self._last_applied_cover = series_cover
                self._fallback_active = false
                logger.info("[BooxCoverSync] Copied Manga series directory cover to:", dest)
                return
            end
        end
        logger.info("[BooxCoverSync] Manga series directory cover not found, falling back to chapter cover")
    end

    -- 2. Check if sidecar cover exists (standard for Light Novels, fallback for Manga)
    if not (ok_ds and DocSettings) then ok_ds, DocSettings = pcall(require, "docsettings") end
    local cover_src = ok_ds and DocSettings and DocSettings.findCustomCoverFile and DocSettings:findCustomCoverFile(filepath)
    if cover_src then
        if self._last_applied_cover == cover_src then
            self._fallback_active = false
            return
        end
        if copy_file(cover_src, dest) then
            self._last_applied_cover = cover_src
            self._fallback_active = false
            logger.info("[BooxCoverSync] Copied sidecar cover to:", dest)
            return
        end
    end

    -- 3. Render document cover via filemanagerbookinfo (fallback)
    if ui and ui.document then
        local ok_bi, FMBookInfo = pcall(require, "apps/filemanager/filemanagerbookinfo")
        if ok_bi and FMBookInfo and FMBookInfo.getCoverImage then
            local img = FMBookInfo:getCoverImage(ui.document)
            if img and img.writeToFile then
                img:writeToFile(dest, "png")
                img:free()
                self._fallback_active = false
                logger.info("[BooxCoverSync] Rendered document cover to:", dest)
                return
            end
        end
    end

    -- 3. Trigger coverimage plugin if loaded
    local coverimage = ui and ui.coverimage
    if not coverimage and ui and ui.plugins then
        for _, plugin in ipairs(ui.plugins) do
            if plugin.name == "coverimage" then
                coverimage = plugin
                break
            end
        end
    end
    if coverimage and coverimage.createCoverImage and ui and ui.doc_settings then
        pcall(function() coverimage:createCoverImage(ui.doc_settings) end)
        self._fallback_active = false
    end
end

function BooxCoverSync:restoreFallback(force)
    if not self.enabled then return end
    if not (ok_dev and Device) then ok_dev, Device = pcall(require, "device") end
    if not (ok_dev and Device and Device.isAndroid and Device:isAndroid()) then
        return
    end

    if not force and self._fallback_active then
        return
    end

    self._last_applied_cover = nil
    local dest = self.screensaver_path or "/sdcard/Pictures/Screensaver/koreaderCover.png"
    if not isPermittedScreensaverPath(dest) then
        dest = "/sdcard/Pictures/Screensaver/koreaderCover.png"
    end
    local fallback = self.fallback_path or "/sdcard/Pictures/Screensaver/fallback.png"
    if not (ok_lfs and lfs) then ok_lfs, lfs = pcall(require, "libs/libkoreader-lfs") end

    local fallback_exists = false
    if fallback and fallback ~= "" then
        if ok_lfs and lfs and lfs.attributes(fallback, "mode") == "file" then
            fallback_exists = true
        else
            local tf = io.open(fallback, "rb")
            if tf then
                fallback_exists = true
                tf:close()
            end
        end
    end

    if fallback_exists then
        if copy_file(fallback, dest) then
            self._fallback_active = true
            logger.info("[BooxCoverSync] Restored fallback screensaver from:", fallback)
        else
            logger.err("[BooxCoverSync] Failed to copy fallback screensaver from:", fallback, "to:", dest)
        end
    else
        pcall(os.remove, dest)
        self._fallback_active = true
    end
end

function BooxCoverSync:init()
    BooxCoverSync.instance = self

    if self.ui and self.ui.menu then
        self.ui.menu:registerToMainMenu(self)
    end

    self:loadSettings()

    if not UIManager._boox_cover_sync_patched then
        UIManager._boox_cover_sync_patched = true
        local orig_quit = UIManager.quit
        UIManager.quit = function(self_ui, ...)
            pcall(function()
                if BooxCoverSync.instance then
                    if BooxCoverSync.instance._pending_fallback_timer then
                        UIManager:unschedule(BooxCoverSync.instance._pending_fallback_timer)
                        BooxCoverSync.instance._pending_fallback_timer = nil
                    end
                    BooxCoverSync.instance:restoreFallback(false)
                end
            end)
            return orig_quit(self_ui, ...)
        end
    end

    logger.info("[BooxCoverSync] Initialized (enabled: " .. tostring(self.enabled) .. ")")
end

function BooxCoverSync:onReaderReady()
    UIManager:nextTick(function()
        self:applyBookCover()
    end)
end

function BooxCoverSync:onCloseDocument()
    if self._pending_fallback_timer then
        UIManager:unschedule(self._pending_fallback_timer)
        self._pending_fallback_timer = nil
    end
    self._pending_fallback_timer = UIManager:scheduleIn(0.2, function()
        self._pending_fallback_timer = nil
        self:restoreFallback()
    end)
end

function BooxCoverSync:onExit()
    if self._pending_fallback_timer then
        UIManager:unschedule(self._pending_fallback_timer)
        self._pending_fallback_timer = nil
    end
    self:restoreFallback(false)
end

function BooxCoverSync:onClose()
    if self._pending_fallback_timer then
        UIManager:unschedule(self._pending_fallback_timer)
        self._pending_fallback_timer = nil
    end
    self:restoreFallback(false)
end

function BooxCoverSync:onRestart()
    if self._pending_fallback_timer then
        UIManager:unschedule(self._pending_fallback_timer)
        self._pending_fallback_timer = nil
    end
    self:restoreFallback(false)
end

function BooxCoverSync:addToMainMenu(menu_items)
    menu_items.boox_cover_sync = {
        text = _("Boox Screensaver Sync"),
        sorting_hint = "search",
        keep_menu_open = true,
        sub_item_table_func = function()
            return {
                {
                    text = _("Enabled"),
                    checked_func = function() return self.enabled end,
                    keep_menu_open = true,
                    callback = function()
                        self.enabled = not self.enabled
                        self:saveSettings()
                    end,
                },
                {
                    text = _("Screensaver target path…"),
                    keep_menu_open = true,
                    callback = function()
                        local d = nil
                        d = InputDialog:new{
                            title = _("Screensaver Target Path"),
                            input = self.screensaver_path,
                            buttons = {
                                {
                                    { text = _("Cancel"), callback = function() UIManager:close(d) end },
                                    {
                                        text = _("Save"),
                                        is_enter_default = true,
                                        callback = function()
                                            local p = d:getInputText()
                                            UIManager:close(d)
                                            if p and p ~= "" then
                                                self.screensaver_path = p
                                                self:saveSettings()
                                            end
                                        end,
                                    },
                                },
                            },
                        }
                        UIManager:show(d)
                    end,
                },
                {
                    text = _("Fallback image path…"),
                    keep_menu_open = true,
                    callback = function()
                        local d = nil
                        d = InputDialog:new{
                            title = _("Fallback Wallpaper Path"),
                            input = self.fallback_path,
                            buttons = {
                                {
                                    { text = _("Cancel"), callback = function() UIManager:close(d) end },
                                    {
                                        text = _("Save"),
                                        is_enter_default = true,
                                        callback = function()
                                            local p = d:getInputText()
                                            UIManager:close(d)
                                            if p and p ~= "" then
                                                self.fallback_path = p
                                                self:saveSettings()
                                            end
                                        end,
                                    },
                                },
                            },
                        }
                        UIManager:show(d)
                    end,
                },
            }
        end,
    }
end

return BooxCoverSync
