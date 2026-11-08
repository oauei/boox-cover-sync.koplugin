# Boox Screensaver Cover Sync (`boox-cover-sync.koplugin`)

A KOReader plugin for Android and Onyx Boox devices that synchronizes the currently open book's cover image to the system screensaver lockscreen path, with support for series covers and fallback wallpapers.

## My Use Case

I use an Onyx Boox e-ink tablet running KOReader and have my lockscreen configured to display an image at `/sdcard/Pictures/Screensaver/koreaderCover.png`.

When reading Light Novels, displaying the book's embedded cover on the lockscreen works well. However, when reading Manga chapters downloaded via Kokomga, individual chapter archive files (CBZ/ZIP) often lack dedicated cover art or only show first-page chapter titles. Meanwhile, Kokomga stores the official series cover as `.cover.jpg` inside the manga series directory.

I built this plugin to solve this issue:
- When I open a Manga chapter, the plugin automatically detects the document type and sets the manga series directory cover (`.cover.jpg`) as my lockscreen screensaver wallpaper.
- When I open a Light Novel (EPUB or text PDF), it uses the book's custom sidecar cover or embedded cover image.
- When I close a book or exit KOReader, it restores my designated fallback wallpaper (`/sdcard/Pictures/Screensaver/fallback.png`) so the tablet returns to a clean standby image.

## General Use Case

This plugin automates lockscreen wallpaper synchronization for KOReader users on Onyx Boox and other Android e-ink devices.

Key features include:
- Automatic synchronization of the current book's cover to a configurable Android filesystem path.
- Context-aware cover selection: uses series directory covers (`.cover.jpg`, `.cover.png`, `cover.jpg`) for Manga, and embedded/sidecar covers for text books.
- Automatic document classification (Manga vs. Light Novel/text).
- Clean fallback wallpaper restoration on document close and application exit.
- In-app configuration menu for enabling/disabling sync and customizing image paths.

## Dependencies

- [KOReader](https://github.com/koreader/koreader): Document viewer running on Android or Onyx Boox hardware.

### Optional Integrations

- [kokomga-bookshelf-bridge.koplugin](https://github.com/oauei/kokomga-bookshelf-bridge.koplugin): Provides shared document classification if present (a standalone classifier is also included as a fallback).
- [Kokomga](https://github.com/JimDBh/kokomga.koplugin): Automatically places `.cover.jpg` in downloaded series folders, which this plugin uses for Manga series covers.

## Installation

Clone this repository into your KOReader plugins directory:

```bash
cd <koreader-directory>/plugins/
git clone https://github.com/oauei/boox-cover-sync.koplugin.git
```

Restart KOReader. You can configure target screensaver paths and fallback wallpaper locations under the KOReader Tools or Settings menu.

## License

This project is licensed under the GNU General Public License v3.0. See [LICENSE](LICENSE) for details.
