-- lib/screensaver_capture.lua
-- Drives KOReader's native ui/screensaver pipeline off-screen into a temporary BlitBuffer
-- so third-party cover-based screensaver patches (banners, progress bars, custom frames)
-- render cleanly to Boox's static screensaver image file without flashing the display.

local ScreensaverCapture = {}

local function isSymlink(p)
    if type(p) ~= "string" or p == "" then return false end
    local ok_lfs, lfs = pcall(require, "libs/libkoreader-lfs")
    if ok_lfs and lfs and type(lfs.symlinkattributes) == "function" then
        local ok_a, mode = pcall(lfs.symlinkattributes, p, "mode")
        return ok_a and mode == "link"
    end
    return false
end

local function decodeImageFile(path)
    if type(path) ~= "string" or path == "" then return nil end
    local ok_ri, RenderImage = pcall(require, "ui/renderimage")
    if ok_ri and RenderImage and type(RenderImage.renderImageFile) == "function" then
        local ok_img, bb = pcall(RenderImage.renderImageFile, RenderImage, path, false)
        if ok_img and bb then
            return bb
        end
    end
    return nil
end

local SCREEN_MUTED_METHODS = {
    "clear",
    "refreshFull",
    "refreshUI",
    "refreshPartial",
    "refreshFast",
    "refreshFlashUI",
    "refreshFlashPartial",
    "saveCurrentBB",
    "restoreFromSavedBB",
    "setRotationMode",
    "switchToPortrait",
    "switchToLandscape",
}

function ScreensaverCapture.captureToFile(opts)
    if type(opts) ~= "table" then
        return false, "invalid options"
    end
    local dest = opts.dest
    if type(dest) ~= "string" or dest == "" then
        return false, "missing destination path"
    end
    if isSymlink(dest) then
        return false, "destination is a symlink"
    end

    local ok_ss, Screensaver = pcall(require, "ui/screensaver")
    if not (ok_ss and Screensaver) then
        return false, "ui/screensaver unavailable"
    end
    local ok_um, UIManager = pcall(require, "ui/uimanager")
    if not (ok_um and UIManager) then
        return false, "ui/uimanager unavailable"
    end
    local ok_dev, Device = pcall(require, "device")
    if not (ok_dev and Device and Device.screen) then
        return false, "device screen unavailable"
    end
    local ok_bb, BlitBuffer = pcall(require, "ffi/blitbuffer")
    if not (ok_bb and BlitBuffer and type(BlitBuffer.new) == "function") then
        return false, "ffi/blitbuffer unavailable"
    end

    local Screen = Device.screen
    if type(Screen.getWidth) ~= "function" or type(Screen.getHeight) ~= "function" then
        return false, "screen dimensions unavailable"
    end

    -- Ensure KOReader has a valid widget-producing screensaver_type on Android (including suspend_screensaver_type)
    local saved_ss_type = nil
    local restored_ss_type = false
    local saved_suspend_ss_type = nil
    local restored_suspend_ss_type = false
    if opts.ensure_default_type ~= false and G_reader_settings
        and type(G_reader_settings.readSetting) == "function"
        and type(G_reader_settings.saveSetting) == "function"
    then
        local show_msg = G_reader_settings:readSetting("screensaver_show_message")
        local current_type = G_reader_settings:readSetting("screensaver_type")
        if current_type == nil or current_type == "disable" then
            pcall(G_reader_settings.saveSetting, G_reader_settings, "screensaver_type", "cover")
        elseif current_type == "message" and not show_msg then
            saved_ss_type = current_type
            restored_ss_type = true
            pcall(G_reader_settings.saveSetting, G_reader_settings, "screensaver_type", "cover")
        end
        local suspend_type = G_reader_settings:readSetting("suspend_screensaver_type")
        if suspend_type == "disable" or (suspend_type == "message" and not show_msg) then
            saved_suspend_ss_type = suspend_type
            restored_suspend_ss_type = true
            pcall(G_reader_settings.saveSetting, G_reader_settings, "suspend_screensaver_type", "cover")
        end
    end

    local ui = opts.ui
    local filepath = opts.filepath
    local manga_cover = opts.manga_cover_path

    -- Save originals for guaranteed restoration
    local orig_um_show = UIManager.show
    local orig_um_close = UIManager.close
    local orig_um_force_repaint = UIManager.forceRePaint
    local orig_um_set_dirty = UIManager.setDirty
    local orig_screen_methods = {}
    for _, name in ipairs(SCREEN_MUTED_METHODS) do
        orig_screen_methods[name] = Screen[name]
    end

    local orig_screen_saver_mode = Device.screen_saver_mode
    local orig_device_rotation_mode = Device.orig_rotation_mode
    local orig_ss_widget = Screensaver.screensaver_widget

    local real_w = Screen:getWidth()
    local real_h = Screen:getHeight()
    if type(real_w) ~= "number" or type(real_h) ~= "number" or real_w <= 0 or real_h <= 0 then
        return false, "invalid screen dimensions"
    end
    local cap_w = math.min(real_w, real_h)
    local cap_h = math.max(real_w, real_h)

    local orig_get_width = Screen.getWidth
    local orig_get_height = Screen.getHeight
    local orig_get_size = Screen.getSize
    local orig_get_rotation = Screen.getRotationMode
    local orig_screen_bb = Screen.bb

    local ok_ds, DocSettings = pcall(require, "docsettings")
    local orig_ds_find_cover = ok_ds and DocSettings and DocSettings.findCustomCoverFile or nil

    local ok_bi, FMBookInfo = pcall(require, "apps/filemanager/filemanagerbookinfo")
    local orig_fm_get_cover = ok_bi and FMBookInfo and FMBookInfo.getCoverImage or nil

    local ui_bookinfo = ui and ui.bookinfo or nil
    local orig_ui_bi_get_cover = (ui_bookinfo and ui_bookinfo ~= FMBookInfo and ui_bookinfo.getCoverImage) or nil

    local ui_doc = ui and ui.document or nil
    local orig_doc_get_cover = (ui_doc and ui_doc.getCoverPageImage) or nil

    local captured_widget = nil
    local offscreen_bb = nil
    local tmp_path = dest .. ".tmp"

    local function restoreAll()
        -- Close Screensaver while Screen.bb is still pointing at offscreen_bb and Screen methods are muted
        if type(Screensaver.close) == "function" then
            pcall(Screensaver.close, Screensaver)
        end

        Screen.bb = orig_screen_bb

        if offscreen_bb and type(offscreen_bb.free) == "function" then
            pcall(offscreen_bb.free, offscreen_bb)
            offscreen_bb = nil
        end

        Screensaver._bcs_capturing = nil
        Screensaver.screensaver_widget = orig_ss_widget
        Device.screen_saver_mode = orig_screen_saver_mode
        Device.orig_rotation_mode = orig_device_rotation_mode
        if restored_ss_type and G_reader_settings and type(G_reader_settings.saveSetting) == "function" then
            pcall(G_reader_settings.saveSetting, G_reader_settings, "screensaver_type", saved_ss_type)
        end
        if restored_suspend_ss_type and G_reader_settings and type(G_reader_settings.saveSetting) == "function" then
            pcall(G_reader_settings.saveSetting, G_reader_settings, "suspend_screensaver_type", saved_suspend_ss_type)
        end

        Screen.getWidth = orig_get_width
        Screen.getHeight = orig_get_height
        Screen.getSize = orig_get_size
        Screen.getRotationMode = orig_get_rotation

        UIManager.show = orig_um_show
        UIManager.close = orig_um_close
        UIManager.forceRePaint = orig_um_force_repaint
        UIManager.setDirty = orig_um_set_dirty

        for _, name in ipairs(SCREEN_MUTED_METHODS) do
            Screen[name] = orig_screen_methods[name]
        end

        if ok_ds and DocSettings and orig_ds_find_cover ~= nil then
            DocSettings.findCustomCoverFile = orig_ds_find_cover
        end
        if ok_bi and FMBookInfo and orig_fm_get_cover ~= nil then
            FMBookInfo.getCoverImage = orig_fm_get_cover
        end
        if ui_bookinfo and orig_ui_bi_get_cover ~= nil then
            ui_bookinfo.getCoverImage = orig_ui_bi_get_cover
        end
        if ui_doc and orig_doc_get_cover ~= nil then
            ui_doc.getCoverPageImage = orig_doc_get_cover
        end
    end

    local ok_run, run_err = xpcall(function()
        Screensaver._bcs_capturing = true

        -- Mute UIManager and Screen side effects during off-screen synthesis
        UIManager.show = function(_self, widget)
            if widget and type(widget.paintTo) == "function" then
                captured_widget = widget
            end
        end
        UIManager.close = function() end
        UIManager.forceRePaint = function() end
        UIManager.setDirty = function() end

        for _, name in ipairs(SCREEN_MUTED_METHODS) do
            if orig_screen_methods[name] ~= nil then
                Screen[name] = function() end
            end
        end

        -- Allocate off-screen BlitBuffer BEFORE driving Screensaver:setup/show and
        -- swap Screen.bb so neither Screensaver nor third-party patches can ever clear
        -- or paint over KOReader's live reader framebuffer.
        local bb_type = (orig_screen_bb and type(orig_screen_bb.getType) == "function" and orig_screen_bb:getType())
            or BlitBuffer.TYPE_BBRGB32
            or BlitBuffer.TYPE_BB8
        offscreen_bb = BlitBuffer.new(cap_w, cap_h, bb_type)
        if not offscreen_bb then
            error("failed to allocate off-screen BlitBuffer")
        end
        Screen.bb = offscreen_bb

        -- Spoof portrait geometry/rotation so Screensaver:show() never attempts
        -- to rotate the live Android window or reallocate Screen.bb in landscape.
        local portrait_rot = Screen.DEVICE_ROTATED_UPRIGHT or 0
        Screen.getWidth = function() return cap_w end
        Screen.getHeight = function() return cap_h end
        if orig_get_rotation ~= nil then
            Screen.getRotationMode = function() return portrait_rot end
        end
        if orig_get_size ~= nil then
            local ok_geom, Geom = pcall(require, "ui/geometry")
            Screen.getSize = function()
                if ok_geom and Geom and type(Geom.new) == "function" then
                    return Geom:new{ w = cap_w, h = cap_h }
                end
                return { x = 0, y = 0, w = cap_w, h = cap_h }
            end
        end

        -- Inject manga series folder cover into KOReader's cover resolution hooks
        if type(manga_cover) == "string" and manga_cover ~= "" then
            if ok_ds and DocSettings and type(orig_ds_find_cover) == "function" then
                DocSettings.findCustomCoverFile = function(ds_self, p)
                    if p == nil or p == filepath then
                        return manga_cover
                    end
                    return orig_ds_find_cover(ds_self, p)
                end
            end
            if ok_bi and FMBookInfo and type(orig_fm_get_cover) == "function" then
                FMBookInfo.getCoverImage = function(bi_self, doc, ...)
                    if doc == nil or (ui and doc == ui.document) then
                        local bb = decodeImageFile(manga_cover)
                        if bb then return bb end
                    end
                    return orig_fm_get_cover(bi_self, doc, ...)
                end
            end
            if ui_bookinfo and type(orig_ui_bi_get_cover) == "function" then
                ui_bookinfo.getCoverImage = function(bi_self, doc, ...)
                    if doc == nil or (ui and doc == ui.document) then
                        local bb = decodeImageFile(manga_cover)
                        if bb then return bb end
                    end
                    return orig_ui_bi_get_cover(bi_self, doc, ...)
                end
            end
            if ui_doc and type(orig_doc_get_cover) == "function" then
                ui_doc.getCoverPageImage = function(doc_self, ...)
                    local bb = decodeImageFile(manga_cover)
                    if bb then return bb end
                    return orig_doc_get_cover(doc_self, ...)
                end
            end
        end

        local function runScreensaverOnce()
            captured_widget = nil
            if type(Screensaver.setup) == "function" then
                Screensaver:setup("suspend")
            end

            -- If RenderImage wasn't available or Screensaver uses image_file, inject manga cover path directly
            if type(manga_cover) == "string" and manga_cover ~= "" then
                local ss_type = Screensaver.screensaver_type
                if (ss_type == nil or ss_type == "cover")
                    and not Screensaver.image
                    and not Screensaver.image_file
                then
                    Screensaver.image_file = manga_cover
                end
            end

            if type(Screensaver.show) ~= "function" then
                error("Screensaver.show is not a function")
            end
            Screensaver.screensaver_widget = nil
            Screensaver:show()

            local w = captured_widget
            if not (w and type(w.paintTo) == "function") then
                w = Screensaver.screensaver_widget
            end
            if w and type(w.paintTo) == "function" then
                return w
            end
            return nil
        end

        local widget = runScreensaverOnce()

        -- If an orphan/uninstalled custom screensaver_type (e.g. "ascii_cover") produced no widget,
        -- temporarily retry once as "cover" while preserving the user's original setting in restoreAll().
        if not widget and Screensaver.screensaver_type ~= "cover"
            and G_reader_settings
            and type(G_reader_settings.readSetting) == "function"
            and type(G_reader_settings.saveSetting) == "function"
        then
            if type(Screensaver.close) == "function" then
                pcall(Screensaver.close, Screensaver)
            end
            if not restored_ss_type then
                saved_ss_type = G_reader_settings:readSetting("screensaver_type")
                restored_ss_type = true
            end
            pcall(G_reader_settings.saveSetting, G_reader_settings, "screensaver_type", "cover")
            local cur_suspend = G_reader_settings:readSetting("suspend_screensaver_type")
            if cur_suspend ~= nil and cur_suspend ~= "cover" then
                if not restored_suspend_ss_type then
                    saved_suspend_ss_type = cur_suspend
                    restored_suspend_ss_type = true
                end
                pcall(G_reader_settings.saveSetting, G_reader_settings, "suspend_screensaver_type", "cover")
            end
            widget = runScreensaverOnce()
        end

        if not widget then
            error(string.format(
                "screensaver produced no paintable widget (type=%s, has_image=%s, has_image_file=%s, has_ui=%s)",
                tostring(Screensaver.screensaver_type),
                tostring(Screensaver.image ~= nil),
                tostring(Screensaver.image_file ~= nil),
                tostring(Screensaver.ui ~= nil)
            ))
        end

        local w = Screen:getWidth()
        local h = Screen:getHeight()
        if type(w) ~= "number" or type(h) ~= "number" or w <= 0 or h <= 0 then
            error("invalid screen dimensions")
        end

        if type(offscreen_bb.fill) == "function" and BlitBuffer.COLOR_WHITE then
            offscreen_bb:fill(BlitBuffer.COLOR_WHITE)
        end

        widget:paintTo(offscreen_bb, 0, 0)

        local ok_u, util = pcall(require, "util")
        if ok_u and util and type(util.makePath) == "function" then
            local dest_dir = dest:match("^(.*)/[^/]+$")
            if dest_dir then
                pcall(util.makePath, dest_dir .. "/")
            end
        end

        if type(offscreen_bb.writeToFile) ~= "function" then
            error("BlitBuffer.writeToFile unavailable")
        end
        local write_res = offscreen_bb:writeToFile(tmp_path, "png")
        if write_res == false then
            pcall(os.remove, tmp_path)
            error("writeToFile returned false")
        end

        if isSymlink(dest) then
            pcall(os.remove, tmp_path)
            error("destination is a symlink")
        end

        local ok_ren, ren_err = os.rename(tmp_path, dest)
        if not ok_ren then
            pcall(os.remove, tmp_path)
            error("os.rename failed: " .. tostring(ren_err))
        end
    end, function(err)
        if debug and type(debug.traceback) == "function" then
            return debug.traceback(tostring(err), 2)
        end
        return tostring(err)
    end)

    restoreAll()

    if not ok_run then
        pcall(os.remove, tmp_path)
        return false, tostring(run_err)
    end
    return true, nil
end

return ScreensaverCapture
