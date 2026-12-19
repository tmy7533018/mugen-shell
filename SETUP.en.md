<p align="right"><b>🇺🇸 English</b> | <a href="SETUP.md">🇯🇵 日本語</a></p>

# mugen-shell: Setup Guide

## Install

**Hyprland 0.56 or newer** and **PipeWire** (`pipewire-pulse`) are required.

### Arch Linux

```bash
sudo pacman -Syu --needed git
git clone https://github.com/tmy7533018/mugen-shell.git
cd mugen-shell
./install.sh
```

To run it without the menu:

```bash
./install.sh --yes
```

`./install.sh --help` lists the options. If you pick the zsh config, it only takes effect when zsh is your login shell, so switch with `chsh -s /usr/bin/zsh`.

The Wi-Fi panel runs on NetworkManager. If systemd-networkd or iwd manages your network, install.sh leaves NetworkManager disabled and the panel cannot control Wi-Fi.

When it finishes, reboot and pick **mugen-shell** from your display manager's session list.

<details>
<summary><b>NixOS</b></summary>

```nix
# /etc/nixos/flake.nix
{
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    home-manager.url = "github:nix-community/home-manager";
    home-manager.inputs.nixpkgs.follows = "nixpkgs";
    mugen-shell.url = "github:tmy7533018/mugen-shell";
    mugen-shell.inputs.nixpkgs.follows = "nixpkgs";
  };

  outputs = { nixpkgs, home-manager, mugen-shell, ... }: {
    nixosConfigurations.mybox = nixpkgs.lib.nixosSystem {
      system = "x86_64-linux";
      modules = [
        ./configuration.nix  # the config nixos-generate-config already made
        mugen-shell.nixosModules.default
        home-manager.nixosModules.home-manager
        ({ ... }: {
          # System layer
          programs.mugen-shell.enable = true;

          # Required: home-manager won't see the mugen-shell overlay without it
          home-manager.useGlobalPkgs = true;
          home-manager.useUserPackages = true;
          home-manager.users.YOUR_USER = {
            imports = [ mugen-shell.homeManagerModules.default ];
            programs.mugen-shell.enable = true;
            programs.mugen-shell.includeSystemDeps = false; # already on the system path
            programs.mugen-shell.quickshellExecutable = "/run/current-system/sw/bin/quickshell";
            home.stateVersion = "26.05";
          };
        })
      ];
    };
  };
}
```

Then run `sudo nixos-rebuild switch --flake "/etc/nixos#mybox"` and log in to the **Hyprland** session. Without a display manager, log in on a TTY and run `start-hyprland`.

**Terminal styling (optional)**: add both lines below and put `source ~/.config/mugen-shell/mugen-shell.zshrc` in your `~/.zshrc`. It is only read when zsh is your login shell, so if it isn't yet, add `programs.zsh.enable = true;` and `users.users.YOUR_USER.shell = pkgs.zsh;` to `configuration.nix`.

```nix
programs.mugen-shell.zsh.enable = true;                    # system layer
home-manager.users.YOUR_USER.programs.mugen-shell.zsh.enable = true;
```

**Japanese input**: install fcitx5 through this option. Installed directly, the IME is not registered for the login session and the input fields cannot use it. This line goes in `configuration.nix`, where `pkgs` is in scope.

```nix
programs.mugen-shell.fcitx5Addons = with pkgs; [ fcitx5-mozc ];
# or:  [ fcitx5-rime ]    for Chinese
# or:  [ fcitx5-hangul ]  for Korean
```

</details>

Personal Hyprland settings go in `~/.config/hypr/configs/user-overrides.lua` (keybindings in `keybind-overrides.lua`). Edits to the files mugen-shell ships under `~/.config/hypr` (except `hypridle.conf`) and `~/.config/matugen` get reverted.

<details>
<summary><b>If you already have Hyprland or GTK settings</b></summary>

- A file of your own that mugen-shell replaced the first time is kept as `*.pre-mugen-shell`.
- Hyprland stops reading `~/.config/hypr/hyprland.conf` from then on, in a plain Hyprland session too, so move what you need into `user-overrides.lua`.
- If `~/.config/hypr` itself is a symlink (a dotfiles setup), mugen-shell leaves it alone and the bar does not start; make it a real directory.
- A symlinked `hyprland.lua` in it is left alone too and the bar does not start; make it a real file, and mugen-shell replaces it with its own.
- To keep your own `hyprland.lua` instead, add the `dofile` line from the top of `~/.config/hypr/configs/mugen-shell.lua` to it without the leading `--`. That starts only the bar: mugen-shell's keybindings and window rules are not loaded, so the bar has no blur and Settings → Blur does nothing.
- If you already had `~/.config/gtk-3.0/gtk.css` or `~/.config/gtk-4.0/gtk.css`, add `@import url("colors.css");` at the top of each; without it GTK apps do not follow the wallpaper colors.
- Your own matugen templates go in `~/.config/matugen/user.toml`, which must start with a `[config]` line.

</details>

---

## Configuring mugen-ai

Configure it under **Settings → Yura**. To edit by hand, **Edit toml** on the same page opens `~/.config/mugen-ai/`; edit `config.toml` there. The template is `ai/config.toml.example`, or `/usr/share/mugen-ai/config.toml.example` on Arch.

If you don't want Yura, skip this section and turn off **Yura in the bar and the corner pop-up** under **Settings → System**.

First steps:

1. **Get a model.** Install Ollama yourself and pull a model, such as `ollama pull qwen3:4b`, or add an API key below.
2. **Allow apps under Allowed apps.** Yura launches nothing until you do.
3. **If `mugen-ai.service` is not running**, start it with the command Yura's chat panel shows.

### Provider API keys

Copy `ai/.env.example` (Arch: `/usr/share/mugen-ai/.env.example`) to `~/.config/mugen-ai/.env` and fill it in, or append directly, keeping only the lines for the providers you use:

```sh
cat >> ~/.config/mugen-ai/.env <<'EOF'
ANTHROPIC_API_KEY=sk-ant-...
GEMINI_API_KEY=...
OPENAI_API_KEY=...
EOF
chmod 600 ~/.config/mugen-ai/.env
systemctl --user restart mugen-ai.service
```

### Choosing a model

Hosted Claude and Gemini drive the tools most reliably. On Ollama use `qwen3:14b`. If you use `qwen3:4b`, turn **Think** on in the chat panel (for the bar's Yura, **Bar Yura thinking** under Settings → Yura → Panel).

<details>
<summary><b>MCP servers</b>: pulling in external tools</summary>

One `[mcp.servers.<name>]` block per server:

```toml
[mcp.servers.memory]
command = "npx"
args = ["-y", "@modelcontextprotocol/server-memory"]
# env = { MEMORY_FILE_PATH = "/home/you/.local/state/mugen-ai/memory.json" }
# disabled = false   # keep the entry but skip spawning it
# trusted = false    # true = skip the approval prompt for this server's tools
```

- `command` has to be on the service's `PATH`. Install Node.js for `npx` servers (on Arch, the `npm` package: `nodejs` alone has no `npx`) or [uv](https://docs.astral.sh/uv/) for `uvx` ones yourself. On Nix, add them to `home.packages`
- For a remote server, use `url = "https://example.com/mcp"` instead of `command`
- Start server names with a lowercase letter and use only lowercase letters, digits and `-`, because tools are named `<name>__<tool>`; a name that starts with a digit or contains `.` or `__` is skipped at startup and shows an error in Settings. Restart `mugen-ai.service` after changes
- `trusted = true` skips the approval prompt for a server you trust
- Keep tokens in `~/.config/mugen-ai/.env` and reference them as `env = { GITHUB_TOKEN = "${GITHUB_TOKEN}" }`; a token that goes in the URL works the same way: `url = "https://example.com/s/${MCP_TOKEN}/mcp"`

</details>

---

## Keybindings

Full list: `Super + /`. To rebind, edit `~/.config/hypr/configs/keybind-overrides.lua` (the list shows how).

| Key | Action |
|---|---|
| `Super + R` | App launcher |
| `Super + Y` / `Super + Shift + Y` | Yura's bar input / chat panel |
| `Super + ,` | Settings |
| `Super + Enter` | Terminal |
| `Super + Backspace` | Close the active window |
| `Super + 1-9` / `Super + 0` | Switch to workspace 1-10 |
| `Super + hjkl` | Move focus, vim-style |
| `Print` / `Super + F12` | Whole-screen screenshot, copied to the clipboard |
| `Shift + Print` / `Super + Shift + F12` | Region screenshot, copied to the clipboard |
| `Ctrl + Print` / `Super + Ctrl + F12` | Screenshot menu (window, gallery) |

---

## Runtime data

Everything lives outside the repo, under XDG dirs:

| Where | What |
|---|---|
| `$XDG_CONFIG_HOME/mugen-shell/settings.json` | Persisted user settings |
| `$XDG_STATE_HOME/mugen-shell/{theme-mode,idle-inhibitor.json,keybinds.json,launcher.json,notifications.json,timer.json,notified.json}` | Toggleable state and exported listings |
| `$XDG_CACHE_HOME/mugen-shell/{colors.json,weather.json,apps_v4.json,apps_v4.sha256,wallp/,wallpaper-thumbs/,clipboard-thumbs/,art/}` | Regenerable cache |
| `$XDG_DATA_HOME/mugen-shell/{wallpapers/,sounds/,timer-sounds/}` | User-supplied media |
| `$XDG_DATA_HOME/mugen-shell/calendar.db` | Calendar SQLite database |
| `$XDG_STATE_HOME/mugen-ai/{history.db,audit.log}` | Yura conversation history (SQLite) and the tool call log (JSONL) |
| `mugen-screenshots/` in your Pictures folder (`XDG_PICTURES_DIR` from `~/.config/user-dirs.dirs`, else `~/Pictures`) | Captured screenshots |

Audio files dropped into `sounds/` and `timer-sounds/` above show up in the Settings dropdowns for notification and timer sounds.

---

## Credits

- [Hyprland](https://hypr.land/): Wayland compositor
- [Quickshell](https://quickshell.org/): Shell framework
- [Matugen](https://github.com/InioX/matugen): Wallpaper-based color generation
- [Cava](https://github.com/karlstav/cava): Audio visualizer
- [Kitty](https://sw.kovidgoyal.net/kitty/): Terminal emulator
- [playerctl](https://github.com/altdesktop/playerctl): Media player control
- [grim](https://sr.ht/~emersion/grim/) / [slurp](https://github.com/emersion/slurp): Screenshot tools
- [cliphist](https://github.com/sentriz/cliphist): Clipboard history
- [LRO WAC moon mosaic](https://commons.wikimedia.org/wiki/File:Moon_nearside_LRO.jpg): the moon on the lock screen. NASA/GSFC/Arizona State University, public domain (bundled brightness-adjusted and scaled down to 320px)