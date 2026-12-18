public enum DefaultConfig {
    public static let text = #"""
# panespace config — i3 syntax. Lives at ~/.config/panespace/config
# Reload: alt+space then shift+r (or `panespace msg reload`). Saving the file reloads it too.
#
# Modifiers: alt (Mod1), cmd (Mod4/super), ctrl, shift, hyper (all four), meh (ctrl+alt+shift)
# Criteria:  [app="regex"] [bundle_id="regex"] [title="regex"] [floating] [tiling]
#            (i3's class/instance are accepted as aliases of app)
# Find names for rules with: panespace list-windows

# Default shortcuts:
#   alt+1…0        switch workspace          alt+shift+1…0   move the window there
#   fn+tab         search and switch windows
#   alt+space      the leader: then ONE key for everything else (a panel lists them)
# Other modifiers: ctrl+alt, cmd, hyper, or Caps Lock (set $mod caps).
set $mod alt

# ── Look ────────────────────────────────────────────────
gaps inner 8
gaps outer 8
smart_gaps off
accordion_padding 30          # how much of neighbouring windows peeks out in tabbed/stacking
default_orientation auto      # horizontal on landscape monitors, vertical on portrait
auto_split yes                # a new window splits the focused one along its longer side (Hyprland's dwindle); "no" = i3
workspace_indicator number    # menu bar, current workspace: number | pill | panes | circle | minimal; all: segmented | dots | tiles
default_border none           # "default_border pixel 2" draws an i3-style outline around the focused window
border_radius 12
#                 border  bg      text    indicator child_border
client.focused    #5294e2 #5294e2 #ffffff #5294e2   #5294e2

# ── Behaviour ───────────────────────────────────────────
workspace_auto_back_and_forth no
# workspaces per_output       # every display gets its own 1, 2, 3…: alt+N means N on the focused display
focus_wrapping yes
mouse_warping output          # move the mouse along when focus jumps to another monitor
# floating_modifier $mod      # hold it and drag: left = move, right = resize. Off: alt+drag goes to the app
workspace_scroll no           # yes: hold floating_modifier and scroll to go to the next/previous workspace
which_key yes                 # while a mode (resize, a leader) is on, a panel lists its keys
focus_follows_mouse no
focus_on_window_activation smart   # an app bringing itself forward doesn't pull you to its workspace; Cmd-Tab and clicks still do. "focus" = always go there
key_layout auto               # keys follow your keyboard layout (AZERTY, Dvorak…); "qwerty" = US key positions
smooth_layout yes             # workspace switches without a flash of empty desktop
animations yes                # windows glide when the layout changes
animation_duration 180        # milliseconds until a move looks finished (it moves on a spring)
gestures yes                  # trackpad: swipe sideways to switch workspace, up/down to zoom the window
gesture_fingers 4             # 3 or 4; turn off macOS's own swipes with the same count (System Settings → Trackpad)

# Full screen is macOS's own (menu bar hidden, edge to edge), from leader f, the green button, ⌃⌘F or an app's
# button: the window leaves the layout while it's full screen and goes back to its tile after.
# "zoom toggle" fills the workspace but stays tiled (title-bar double-click, swipe up).
native_fullscreen macos

# ── Workspaces ──────────────────────────────────────────
bindsym $mod+1 workspace number 1
bindsym $mod+2 workspace number 2
bindsym $mod+3 workspace number 3
bindsym $mod+4 workspace number 4
bindsym $mod+5 workspace number 5
bindsym $mod+6 workspace number 6
bindsym $mod+7 workspace number 7
bindsym $mod+8 workspace number 8
bindsym $mod+9 workspace number 9
bindsym $mod+0 workspace number 10

bindsym $mod+Shift+1 move container to workspace number 1
bindsym $mod+Shift+2 move container to workspace number 2
bindsym $mod+Shift+3 move container to workspace number 3
bindsym $mod+Shift+4 move container to workspace number 4
bindsym $mod+Shift+5 move container to workspace number 5
bindsym $mod+Shift+6 move container to workspace number 6
bindsym $mod+Shift+7 move container to workspace number 7
bindsym $mod+Shift+8 move container to workspace number 8
bindsym $mod+Shift+9 move container to workspace number 9
bindsym $mod+Shift+0 move container to workspace number 10

# Pin workspaces to monitors (primary, secondary, 1, 2, or part of the display name):
# workspace 9 output secondary primary

# ── Leader: alt+space, then ONE key ─────────────────────
bindsym fn+tab switcher
bindsym $mod+space mode "leader"
mode --oneshot "leader" {
    bindsym space switcher                         # alt+space twice: search every window by app or title
    bindsym j hints                                # a letter on every window: type it to jump there
    bindsym Shift+j hints swap                     # …or to swap the focused window with it
    bindsym Return exec osascript -e 'tell application "Terminal" to do script ""' -e 'tell application "Terminal" to activate'
    bindsym q kill
    bindsym w focus up
    bindsym a focus left
    bindsym s focus down
    bindsym d focus right
    bindsym Shift+w move up
    bindsym Shift+a move left
    bindsym Shift+s move down
    bindsym Shift+d move right
    bindsym e layout toggle split                  # side-by-side ↔ stacked
    bindsym g layout toggle tabbed split
    bindsym v focus mode_toggle                    # between the tiles and the floating windows
    bindsym t floating toggle
    bindsym z zoom toggle                          # fill the workspace, stay tiled
    bindsym f fullscreen toggle
    bindsym b balance                              # every tile the same size again
    bindsym c move position center                 # center a floating window
    bindsym p pseudo toggle                        # keep the window's own size, centered in its tile
    bindsym Shift+p pin toggle                     # float it and keep it on screen on every workspace
    bindsym minus scratchpad show
    bindsym Shift+minus move scratchpad
    bindsym Tab workspace back_and_forth           # the last workspace
    bindsym i immersive toggle                     # hide the menu bar
    bindsym x move workspace to output next
    bindsym Shift+x swap workspace with output next   # the two displays trade workspaces
    bindsym grave focus output next
    bindsym r mode "resize"
    bindsym Shift+r reload
    bindsym Shift+e exit
    bindsym Escape mode "default"
}

mode "resize" {
    # Each key moves the window's border that way (left always moves it left, whichever side it is on).
    bindsym h resize left 50 px or 5 ppt
    bindsym j resize down 50 px or 5 ppt
    bindsym k resize up 50 px or 5 ppt
    bindsym l resize right 50 px or 5 ppt
    bindsym Left resize left 50 px or 5 ppt
    bindsym Down resize down 50 px or 5 ppt
    bindsym Up resize up 50 px or 5 ppt
    bindsym Right resize right 50 px or 5 ppt
    bindsym b balance
    bindsym Return mode "default"
    bindsym Escape mode "default"
}

# ── Rules ───────────────────────────────────────────────
for_window [app="^(System Settings|System Preferences|Calculator|Archive Utility|Installer|Software Update|Photo Booth|QuickTime Player)$"] floating enable
for_window [app="^Finder$" title="^(Copy|Move|Delete|Connect to Server|.* Info)$"] floating enable
# assign [app="^Slack$"] 9
# for_window [app="^Spotify$"] move container to workspace number 8
"""#
}
