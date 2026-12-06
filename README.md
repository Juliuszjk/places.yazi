# places.yazi

A places column for [Yazi](https://github.com/sxyazi/yazi). It takes the place of the parent pane
and lists, in one fixed-width column:

- **Back**: the parent folder (`h`) and the previously visited folder (`H`)
- **Drives**: mounted disks with size and a usage bar (red from 80%), shown as used / size on every row once all of them fit
- **Devices**: removable media (mount / unmount) and an optional phone mount
- **Places**: your favourite folders
- **Trash**: item count and size

The layout becomes `places | current | preview`. On terminals narrower than `min_width` Yazi's
own layout is used.

![screenshot](assets/screenshot.png)

## Installation

```sh
ya pkg add Juliuszjk/places
```

## Setup

In `~/.config/yazi/init.lua`:

```lua
require("places"):setup()
```

All options are optional. An example:

```lua
require("places"):setup {
	labels = { ["/mnt/data"] = "Data" },
	places = { "~", "~/Documents", "~/Downloads", "~/Projects", "~/Pictures" },
	phone = {
		path = "~/Phone",
		label = "Phone",
		mount_cmd = { "simple-mtpfs" },
		unmount_cmd = { "fusermount", "-uz" },
	},
}
```

## Keymap

In `~/.config/yazi/keymap.toml`:

```toml
[[mgr.prepend_keymap]]
on   = [ "b" ]
run  = "plugin places"
desc = "Focus the places column"

[[mgr.prepend_keymap]]
on   = [ "g", "u" ]
run  = "plugin places -- jump usb"
desc = "Go to the first mounted removable device"

[[mgr.prepend_keymap]]
on   = [ "g", "a" ]
run  = "plugin places -- jump phone"
desc = "Go to the phone mount"
```

`b` is free in Yazi's default keymap; pick any key you like.

## Keys

While the column is focused (the status bar shows `PLACES` and the bottom line of the column lists
the actions of the selected row):

| Key                   | Action                                       |
| --------------------- | -------------------------------------------- |
| `j` / `k`, arrows     | Move the selection                           |
| `Enter`, `l`, `Right` | Open the selected row                        |
| `h`, `Left`           | Go to the parent folder                      |
| `H`                   | Go to the previous folder                    |
| `m`                   | Mount the selected device or phone           |
| `e`                   | Unmount the selected device or phone         |
| `Esc`, `q`, `b`       | Leave the column                             |

Any other key leaves the column as well. Rows can also be clicked with the mouse.

## Options

| Option      | Default                                                    | Description |
| ----------- | ---------------------------------------------------------- | ----------- |
| `width`     | `28`                                                       | Width of the column. Drag the rail on its right to resize it for the session. |
| `min_width` | `100`                                                      | Below this terminal width the column is hidden. |
| `drives`    | auto-detected                                              | List of `{ path, label?, icon? }` (or plain paths) to show instead. Unmounted ones show `off`. |
| `labels`    | `{}`                                                       | Labels by mount point for detected drives and devices, e.g. `{ ["/"] = "System" }`. |
| `places`    | `~`, Desktop, Documents, Downloads, Pictures, Music, Videos | List of paths or `{ path, label?, icon? }`. Folders that do not exist are hidden. |
| `phone`     | off                                                        | `{ path, label?, icon?, mount_cmd?, unmount_cmd? }`. The commands are argument lists; the path is appended. Defaults: `{ "simple-mtpfs" }` and `{ "fusermount", "-u" }`. |
| `trash`     | `$XDG_DATA_HOME/Trash`                                     | Trash directory, or `false` to hide the section. |
| `colors`    | from the theme                                             | Overrides: `primary`, `on_primary`, `secondary`, `on_secondary`, `tertiary`, `error`, `dim`. |

Paths may start with `~`.

**Drive detection** lists every mounted block device once (btrfs subvolumes and bind mounts of the
same device collapse into the shortest mount point), skipping loop devices, squashfs/ISO images,
FUSE mounts and removable media. Labels come from the filesystem label, then the mount point name.

**Devices** are removable disks and anything mounted under `/run/media/$USER` or `/media/$USER`.
Mounting uses `udisksctl mount`; unmounting uses `udiskie-umount` when installed (it also locks LUKS
devices), otherwise `udisksctl unmount`.

**Colours** follow your flavor: primary = `mode.normal_main`, secondary = `mode.select_main`,
error = `mode.unset_main`, tertiary = `which.desc`, dim = `mgr.border_style`.

## Requirements

- Yazi 26.x or newer (tested with 26.9.1), Linux
- A Nerd Font for the icons
- `df` and `du` (coreutils)
- Optional: `udisks2` (mounting devices), `udiskie` (unmounting), `simple-mtpfs` or another FUSE tool for a phone

## Caveats

- The "previous folder" row mirrors Yazi's back history through the undocumented `ind-stash`
  event. If a future Yazi release changes it, the row stays empty, but everything else keeps working.
- Yazi has no focus API for plugins, so the focused column is a key loop; while it runs, the
  status bar shows `1 left` as for any running plugin task.
- Yazi's `g` jumps do not work while the column is focused; leave it first.

## License

MIT
