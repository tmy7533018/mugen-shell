-- mugen-shell autostart for a Hyprland Lua config. If you already have your own
-- hyprland.lua, adopt just this snippet by adding near the top:
--
--     dofile(os.getenv("HOME") .. "/.config/hypr/configs/mugen-shell.lua")

-- hyprland.lua already resolved this; adopting the snippet from your own config leaves it unset.
local configHome = MUGEN_CONFIG_HOME or (os.getenv("HOME") .. "/.config")

-- Lets the shell's Hypr dispatch facade detect the Lua config synchronously,
-- so a dispatch fired at shell startup picks the hl.dsp.* syntax right away.
hl.env("HYPR_CONFIG_LUA", "1")

-- Hyprland 0.57+ otherwise starts hyprland-session.target itself, raising the bar unordered with its env import and again at hyprland.start.
hl.env("HYPRLAND_NO_SD_TARGET", "1")

-- Compositor settings the lock screen depends on. Split out from autostart
-- because these change how the session behaves while locked.
hl.config({
    misc = {
        -- Without xray Hyprland primes the output black under the lock, so the
        -- face has nothing to fade against and the bar cannot morph into it.
        -- ⚠️ It also means anything the lock surface leaves translucent shows
        -- the desktop. Turn it off if you make the face see-through.
        session_lock_xray          = true,
        -- All-or-nothing and held for as long as the surface exists, so it
        -- cannot be animated. The lock raises it itself while it is up.
        session_lock_blur          = false,
        -- Without this a lock client that died cannot be replaced and the only
        -- way back is a TTY: the second client is killed with
        -- "wl_display error: invalid object".
        allow_session_lock_restore = true,
    },
})

-- An open bar panel holds the keyboard but not the pointer, so a press elsewhere reaches it only as this event.
for _, button in ipairs({ "mouse:272", "mouse:273", "mouse:274" }) do
    hl.bind(button, hl.dsp.event("mugen-shell:pointer-press"), { non_consuming = true })
end

hl.on("hyprland.start", function()
    -- One shell so the import lands first; graphical-session.target refuses a manual start, so the session target pulls it up.
    -- A bar that outlived the previous compositor keeps its address, and an active target won't pull one stuck at the start limit; a disabled bar stays off.
    hl.exec_cmd("sh -c 'systemctl --user import-environment WAYLAND_DISPLAY XDG_CURRENT_DESKTOP HYPRLAND_INSTANCE_SIGNATURE && { systemctl --user reset-failed mugen-shell.service; systemctl --user try-restart mugen-shell.service; systemctl --user start mugen-shell-session.target; systemctl --user is-enabled --quiet mugen-shell.service && systemctl --user start mugen-shell.service; }'")
    hl.exec_cmd("sh -lc 'sleep 1; " .. configHome .. "/quickshell/mugen-shell/scripts/wallp-restore.sh'")
    hl.exec_cmd(configHome .. "/quickshell/mugen-shell/scripts/yura-window.sh")
    hl.exec_cmd(configHome .. "/quickshell/mugen-shell/scripts/blur.sh boot")
    hl.exec_cmd(configHome .. "/hypr/scripts/hypridle-auto-start.sh")
    hl.exec_cmd("wl-paste --type text  --watch cliphist store")
    hl.exec_cmd("wl-paste --type image --watch cliphist store")
    hl.exec_cmd("systemctl --user start hyprpolkitagent")
end)

-- HYPRLAND_NO_SD_TARGET also skips Hyprland's own stop on exit, and a target left up relaunches the bar with no compositor.
hl.on("hyprland.shutdown", function()
    hl.exec_cmd("systemctl --user stop graphical-session.target")
end)
