# monitor-osd

Control your monitor's on-screen settings (brightness, contrast, input, volume, colour...) from Linux over DDC/CI, using a terminal UI or one-shot commands. Built for the case where the monitor's physical buttons don't work.

- Shows the monitor model and specs, and only the settings and inputs that monitor actually has.
- Works with one or two monitors; pick one in the interface or with `--monitor`.
- One command switches input (`monitor-osd --set input hdmi`), so it can be bound to a key or macropad button.
- Flicker-free TUI, cached detection so repeat commands are fast.

It is a single Bash script on top of [`ddcutil`](https://www.ddcutil.com/).

## Contents

1. [Setup on Fedora](#setup-on-fedora)
2. [Interactive mode](#interactive-mode)
3. [Command line](#command-line)
4. [Switching input with one key (macropad)](#switching-input-with-one-key-macropad)
5. [Two monitors](#two-monitors)
6. [Other monitor brands and quirks](#other-monitor-brands-and-quirks)
7. [Files and environment](#files-and-environment)
8. [Troubleshooting](#troubleshooting)
9. [Other tools](#other-tools)

## Setup on Fedora

Run once.

1. Install ddcutil and put the script on your `PATH`:

   ```bash
   sudo dnf install ddcutil
   install -Dm755 monitor-osd.sh ~/.local/bin/monitor-osd
   ```

   `~/.local/bin` is on the default `PATH` of Fedora. Log out and in again if `monitor-osd` is not found.

2. Load the I2C module now and on every boot:

   ```bash
   sudo modprobe i2c-dev
   echo i2c-dev | sudo tee /etc/modules-load.d/i2c-dev.conf
   ```

3. Give your user access to the I2C devices. `ddcutil` 2.x installs a udev rule that does this:

   ```bash
   sudo udevadm control --reload-rules && sudo udevadm trigger
   ```

   Then log out and back in. If `ddcutil detect` still needs `sudo`, add yourself to the `i2c` group instead:

   ```bash
   sudo groupadd -f i2c && sudo usermod -aG i2c "$USER"
   ```

   and log out and in again.

4. Turn on **DDC/CI** in the monitor's own menu (usually under Others, Settings or System). Without it nothing works. If the buttons are broken, do this step with another way of reaching the menu first.

5. Check it works:

   ```bash
   ddcutil detect
   monitor-osd --list
   ```

`monitor-osd --setup` prints the same steps for your distribution.

## Interactive mode

```bash
monitor-osd
```

The header shows the monitor name, connector, and specs (size, native resolution and refresh rate, year, MCCS version). Only settings the monitor reports are listed.

| Key | Action |
|---|---|
| Up / Down | Select a setting |
| Left / Right | Sliders: change by 1. Choice lists (input, preset): move the highlight |
| PgUp / PgDn | Sliders: change by 10 |
| Home / End | Minimum / maximum (first / last option for choices) |
| Enter | Apply the highlighted option. Destructive entries (Restore..., Power Mode) need Enter twice |
| 1-9 | Apply the Nth option of the selected choice list immediately |
| Tab | Switch monitor (when there are two) |
| r | Re-read values from the monitor |
| ? | Short help |
| q / Esc | Quit |

How it behaves:

- Choice lists show every option when selected, for example `1:VGA-1 [2:DisplayPort-1*] 3:HDMI-1`. `[ ]` is the highlight and `*` is the active option. Nothing is sent until you press Enter, so you cannot blank the screen by passing over an input.
- Slider changes show instantly. Holding a key sends a single command when you pause.
- Switching to an input with no signal blanks the screen until the monitor falls back or you switch back from the source that is connected.

Start with `--raw` to also list vendor-specific settings the monitor reports.

## Command line

```bash
monitor-osd --list                      # monitors, connector, specs
monitor-osd --info                      # specs plus every setting and its options
monitor-osd --inputs                    # inputs this monitor has (* = active)
monitor-osd --get brightness
monitor-osd --set brightness 40
monitor-osd --set brightness +10        # relative
monitor-osd --set input hdmi            # by name
monitor-osd --set input 0x11            # by raw value
monitor-osd --caps                      # raw DDC/CI capabilities
```

Options:

| Option | Meaning |
|---|---|
| `-m`, `--monitor <sel>` | Choose a monitor: number from `--list`, or part of its model, connector (`DP-1`) or serial. `-d` is an alias |
| `-a`, `--all` | Run `--get`, `--set`, `--info`, `--inputs` on every monitor |
| `-q`, `--quiet` | No output on success |
| `-n`, `--notify` | Desktop notification with the result (needs `notify-send`) |
| `-r`, `--refresh` | Ignore cached detection and capabilities |
| `--raw` | TUI: also show vendor-specific settings |
| `--sleep <x>` | ddcutil sleep multiplier (default `0.5`; raise it if the monitor is flaky) |

Feature names: `brightness`, `contrast`, `sharpness`, `volume`, `mute`, `input`, `colorpreset`, `displaymode`, `powermode` and others from `--info`, or any hex code (`0x10`).

Input names are matched against what the monitor reports, ignoring case and punctuation: `dp`, `dp1`, `displayport`, `hdmi`, `hdmi2`, `vga`. A bare name that fits more than one input (`hdmi` on a monitor with two) is rejected and the options are listed.

Exit codes: `0` ok, `1` failed, `2` bad usage or monitor selection, `3` no controllable display.

## Switching input with one key (macropad)

The script is already the "switch" command, so no wrapper is needed:

```bash
monitor-osd --set input dp --quiet --notify
monitor-osd --set input hdmi --quiet --notify
```

Repeat runs reuse the cached detection, so a key press takes a fraction of a second after the first run. Presses made at the same time are queued, not mixed.

### Bind keys in GNOME

1. Program the macropad to send key chords nobody else uses, for example `Ctrl+Alt+Shift+1` and `Ctrl+Alt+Shift+2`. F13-F24 may also work; try them first.
2. Open **Settings > Keyboard > View and Customize Shortcuts > Custom Shortcuts**, add one shortcut per input, and set the command to the full path, for example `/home/you/.local/bin/monitor-osd --set input dp -q -n`.

Command-line equivalent for two shortcuts (this replaces the existing custom-shortcut list, so merge it first if you already have some):

```bash
P=/org/gnome/settings-daemon/plugins/media-keys/custom-keybindings
S=org.gnome.settings-daemon.plugins.media-keys
gsettings set $S custom-keybindings "['$P/monitor-dp/', '$P/monitor-hdmi/']"

gsettings set $S.custom-keybinding:$P/monitor-dp/ name    'Monitor: DisplayPort'
gsettings set $S.custom-keybinding:$P/monitor-dp/ command "$HOME/.local/bin/monitor-osd --set input dp -q -n"
gsettings set $S.custom-keybinding:$P/monitor-dp/ binding '<Ctrl><Alt><Shift>1'

gsettings set $S.custom-keybinding:$P/monitor-hdmi/ name    'Monitor: HDMI'
gsettings set $S.custom-keybinding:$P/monitor-hdmi/ command "$HOME/.local/bin/monitor-osd --set input hdmi -q -n"
gsettings set $S.custom-keybinding:$P/monitor-hdmi/ binding '<Ctrl><Alt><Shift>2'
```

Shortcuts run as you, so the I2C permission setup above is all that is needed. This works on Wayland.

### Other ways

- **`keyd` or `input-remapper`**: bind a key of one specific device (the macropad) to a command, so the key never clashes with your keyboard.
- **Several monitors**: add `-m <selector>` to each command, or `--all` to hit them all.

### If the other input is a different computer

Once the monitor shows the other computer, many monitors stop answering DDC on this machine's cable, so "go to DisplayPort" from here may fail until the monitor is back on this input. Use one explicit command per input, not a toggle, and put a button on the other computer (or a macropad that reaches both) to switch back. Whether it works depends on the monitor, so test it.

## Two monitors

- The interactive mode opens a picker when it finds more than one monitor, then remembers your choice. Tab switches inside the interface.
- Command-line calls use the remembered monitor, or `--monitor`. With two monitors and nothing chosen, the command stops and lists them.
- `--all` applies one command to both. If one monitor lacks that input or setting, an error is shown for it and the other still runs (the exit code is `1`).

## Other monitor brands and quirks

Settings and inputs come from what each monitor reports (its DDC/CI capabilities), not from a fixed list, so different brands work without changes. Some monitors report wrong data; the per-monitor override file fixes that.

Create `~/.config/monitor-osd/<key>.conf`. The key is shown by `monitor-osd --info` under "Override". It is made of manufacturer, model and serial.

```ini
# Inputs the monitor really has (hex VCP values for input 60)
inputs=0f,11,05

# Name any value of any setting: label.<code>.<value>=Name
label.60.05=HDMI-1
label.60.0f=DisplayPort

# Any other setting's options: values.<code>=hex,hex
values.14=01,05,08

# Longer waits for slow monitors (default 0.5)
sleep=1.0

# Send "Save Current Settings" after each change (some Iiyama models)
save=1
```

Typical cases:

- **Wrong or missing inputs**: use `inputs=`. Find the values by running `ddcutil getvcp 60` while the monitor shows each input; it prints the value for the active one.
- **USB-C**: no standard value exists, so add `label.60.<value>=USB-C`.
- **Monitor returns nothing**: raise `sleep=`.
- **Several identical monitors**: they are told apart by serial or connector.
- **Laptop panel**: it uses sysfs backlight (brightness only) and shows up as its own entry next to external monitors.

## Files and environment

| Path | Purpose |
|---|---|
| `~/.cache/monitor-osd/scan` | Detected monitors; refreshed when a display is plugged or unplugged |
| `~/.cache/monitor-osd/<key>.caps` | Capabilities of one monitor |
| `~/.config/monitor-osd/config` | Remembered monitor (`monitor=<key>`) |
| `~/.config/monitor-osd/<key>.conf` | Per-monitor overrides |
| `$XDG_RUNTIME_DIR/monitor-osd.lock` | Serialises command-line runs |

`MONITOR_OSD_SLEEP` sets the default sleep multiplier. `XDG_CONFIG_HOME` and `XDG_CACHE_HOME` are honoured.

Use `--refresh` after changing monitors, cables or an override, or delete the cache folder.

## Troubleshooting

| Symptom | What to try |
|---|---|
| "No controllable display found" | Run `ddcutil detect`. Check the steps in [Setup](#setup-on-fedora): `i2c-dev` loaded, permissions, DDC/CI enabled. The monitor may be on another input |
| "Using 'sudo ddcutil'" warning | Permissions are not set up; see step 3 |
| No settings listed / "did not answer" | DDC/CI is off in the monitor menu, or the monitor needs `sleep=1.0` |
| A wrong input appears, or one is missing | Use `inputs=` in the override file |
| Brightness will not change | Some monitors lock settings in certain modes (dynamic contrast, cinema mode). Switch to a custom mode |
| Value ends up 1 off | Normal for some monitors |
| Works on the monitor directly but not through a dock | Docks with DisplayPort MST often block DDC. Plug in directly |
| Nvidia driver | Needs special driver settings; see the [ddcutil Nvidia notes](https://www.ddcutil.com/nvidia/) |
| Detection looks stale after hot-plugging | `monitor-osd --refresh`. With Nvidia the sysfs status can lag |
| KDE Plasma and `ddcutil` 2.x errors | PowerDevil holds a lock on the bus; see the ddcutil FAQ about `--disable-cross-instance-locks` |
| Slow first start | The capabilities read can take several seconds once; it is cached afterwards |

For a full diagnosis, `ddcutil environment` and `ddcutil interrogate` help.

## Other tools

Nothing found combines a terminal UI, auto-detected inputs and a one-shot command, so this script stays on top of `ddcutil`.

| Tool | Notes |
|---|---|
| `ddcutil` | The backend used here. Command line only, no input names or UI |
| `ddcui` | Qt GUI by the ddcutil author. Complete, but graphical and no one-click switching |
| `ddccontrol` / `gddccontrol` | Older, database driven; largely superseded by `ddcutil` |
| GNOME "Brightness control using ddcutil" extension, KDE PowerDevil | Brightness only |
| `ddcutil-service` | D-Bus service for other applications |

Check `dnf search ddcui` for what your Fedora release carries.
