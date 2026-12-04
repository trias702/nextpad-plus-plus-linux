# Local Nextpad++ build: setting up a new machine

This branch (`local/main-lastfocus` on `trias702/nextpad-plus-plus-linux`)
is upstream `main` plus a few fixes that are not in an official release yet.
`tools/setup-local.sh` rebuilds all of it, plus the patched ComparePlus
plugin, on a fresh Debian/Ubuntu machine (arm64 or amd64).

## What is included

| Fix | Where | Upstream |
|---|---|---|
| Files opened from other apps go to the Nextpad++ window used last | `src/instance_router.c` | PR nextpad-plus-plus/nextpad-plus-plus-linux#41 |
| Dock/taskbar menu "Open New Window" opens a new window | `packaging/nextpad-plus-plus.desktop` | PR nextpad-plus-plus/nextpad-plus-plus-linux#42 |
| Plugin keyboard shortcuts (e.g. ComparePlus Alt+D) work from startup | `src/main.c` | issue #31: closed, but the maintainer's own fix is not in the public source yet |
| ComparePlus: identical files no longer leave a split that Clear can't remove | `trias702/ComparePlus.linux`, branch `fix/clear-on-files-match` | PR nextpad-plus-plus-plugins/ComparePlus.linux#1 |

The package is the official 1.1.2.1 `.deb` with only the program and its
launcher file replaced, so its resources and its Scintilla library are the
official ones. `tools/make-local-deb.sh` explains why each build step and
check exists.

## Quick start

```sh
curl -fsSLO https://raw.githubusercontent.com/trias702/nextpad-plus-plus-linux/local/main-lastfocus/tools/setup-local.sh
bash setup-local.sh --install-plugin --mime
```

1. If build packages are missing, the script prints one `sudo apt install …`
   line. Run it, then run the script again.
2. When it finishes, it prints the command that installs the package:
   `sudo apt install --allow-downgrades ~/github/nextpad-plus-plus-linux/Nextpad++v1.1.2.1+local_<arch>.deb`

Options:

- `--install-plugin` installs the patched ComparePlus into
  `~/.local/share/nextpad++/plugins/ComparePlus`. Any existing copy is first
  backed up next to the `plugins` folder. Close Nextpad++ before using it.
- `--mime` makes Nextpad++ the default app for text, JSON, YAML and XML files.
  `~/.config/mimeapps.list` is backed up first.
- `--dir DIR` sets where the repositories are cloned (default `~/github`).
- `--suffix NAME` sets the package version to `1.1.2.1+NAME` (default `local`).

Without the two install options, the script only writes to `--dir`,
`~/.cache/npp-libxml2-static` and temporary folders. It never runs `sudo`.
Rerunning it is safe. Existing clones are only fast-forwarded, and the script
stops if they have uncommitted changes.

## Bringing your settings over

Nextpad++ keeps everything in `~/.local/share/nextpad++`: preferences,
shortcuts (including Alt+D / Ctrl+Alt+D for ComparePlus), themes, sessions,
user-defined languages, and plugins with their settings in `plugins/Config`.
Copy that folder from the old machine **before the first launch**, for example:

```sh
rsync -a oldmachine:.local/share/nextpad++/ ~/.local/share/nextpad++/
```

If the old machine has a different CPU type (arm64 vs amd64), its plugin
`.so` files will not load on the new one. Reinstall plugins through
Plugins → Plugins Admin, and rerun `setup-local.sh --install-plugin` for
ComparePlus.

## Rolling back

```sh
sudo apt install --allow-downgrades ~/github/nextpad-plus-plus-linux/Nextpad++v1.1.2.1_<arch>.deb
```

That reinstalls the official package, which the script downloaded and checked
against the release's `SHA256SUMS`.

## When upstream catches up

Once a release contains all of the fixes above, install the official package
and drop this branch. To check whether a release already contains a fix,
compare its source against the commits on this branch
(`git log origin/main..local/main-lastfocus`). The public release tags have
lagged the released binaries before, so check the code itself, not just the
tag.
