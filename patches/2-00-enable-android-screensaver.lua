-- 2-00-enable-android-screensaver.lua
-- Runs during KOReader's early patch phase (alphabetically before other 2-*.lua patches).
-- Enables Device:supportsScreensaver() on Android so KOReader's native Sleep Screen menu
-- is exposed and third-party cover-based screensaver patches load normally, while leaving
-- Device:canSuspend() untouched so Android power management is unaffected.

local ok_dev, Device = pcall(require, "device")
if not (ok_dev and Device and type(Device.isAndroid) == "function" and Device:isAndroid()) then
    return
end

if Device._bcs_android_screensaver_patch_loaded then
    return
end
Device._bcs_android_screensaver_patch_loaded = true

Device.supportsScreensaver = function()
    return true
end

if type(Device.hasScreensaver) == "function" then
    Device.hasScreensaver = function()
        return true
    end
end

-- Prevent KOReader's native suspend hook from pushing a modal ScreenSaverWidget
-- or touching Screen.bb on Android sleep (Android OS owns the lockscreen;
-- boox-cover-sync drives Screensaver off-screen with _bcs_capturing = true,
-- and manual "Preview sleep screen" uses a non-"suspend" event).
local ok_ss, Screensaver = pcall(require, "ui/screensaver")
if ok_ss and Screensaver and not Screensaver._bcs_android_show_guarded then
    Screensaver._bcs_android_show_guarded = true
    if type(Screensaver.setup) == "function" then
        local orig_setup = Screensaver.setup
        Screensaver.setup = function(self, event, event_message, ...)
            if not self._bcs_capturing and event == "suspend" then
                self.event = event
                return
            end
            return orig_setup(self, event, event_message, ...)
        end
    end
    if type(Screensaver.show) == "function" then
        local orig_show = Screensaver.show
        Screensaver.show = function(self, ...)
            if not self._bcs_capturing and self.event == "suspend" then
                return
            end
            return orig_show(self, ...)
        end
    end
end

local ok_log, logger = pcall(require, "logger")
if ok_log and logger and type(logger.info) == "function" then
    logger.info("[BooxCoverSync] Early patch enabled Device:supportsScreensaver() on Android")
end
