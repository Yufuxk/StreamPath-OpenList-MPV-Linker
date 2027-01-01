<h1 align="center">StreamPath</h1>

<p align="center"><a href="README.md"><kbd>简体中文</kbd></a> · <strong>English</strong></p>

<p align="center">Browse network storage, local media, and media servers on Windows, with playback powered by MPV.</p>
<p align="center">Windows 10/11 x64 · WebDAV / SMB / FTP / NFS · Jellyfin / Emby · Media Library</p>
<p align="center"><a href="#quick-start">Quick Start</a> · <a href="#getting-started-with-the-media-library">Media Library Guide</a> · <a href="docs/PROJECT.md">Technical Details & Compatibility</a></p>

[StreamPath CLI](docs/cli/README.md) manages local and WebDAV libraries. Use `spc playlist list --output table` to browse playlists in a terminal, or use `--json` in scripts. The guide is in Simplified Chinese.

<p align="center"><img src="docs/images/readme/library-home.png" alt="Media Library Home" width="100%"></p>
<p align="center"><sub>Media Library Home</sub></p>

<table>
  <tr>
    <td width="50%"><img src="docs/images/readme/movie-showcase.png" alt="Daily Picks Showcase" width="100%"></td>
    <td width="50%"><img src="docs/images/readme/series-detail.png" alt="Title Details and Cast" width="100%"></td>
  </tr>
  <tr>
    <td align="center"><sub>Daily Picks Showcase</sub></td>
    <td align="center"><sub>Title Details and Cast</sub></td>
  </tr>
</table>

<table>
  <tr>
    <td width="50%"><img src="docs/images/readme/episode-list.png" alt="Episode List" width="100%"></td>
    <td width="50%"><img src="docs/images/readme/work-relations.png" alt="Work Relationships" width="100%"></td>
  </tr>
  <tr>
    <td align="center"><sub>Episode List</sub></td>
    <td align="center"><sub>Work Relationships</sub></td>
  </tr>
</table>

<p align="center"><img src="docs/images/readme/all-titles.png" alt="All Titles" width="100%"></p>
<p align="center"><sub>All Titles</sub></p>

## What Can StreamPath Do?

| Feature | Description |
| --- | --- |
| 🎬 Media Library | Browse movies, TV series, collections, daily picks, title details, and episodes. Supports TMDB and local NFO metadata. |
| 🌐 Multiple Sources | Browse WebDAV, SMB, FTP/FTPS, NFS, and local folders, or connect to Jellyfin and Emby. |
| ▶️ Video & Music | Play video, audio, and STRM files with MPV. Supports resume playback, automatic episode transitions, external subtitles and fonts, lyrics, and cover art. |
| 💿 Discs | Blu-ray ISO/BDMV supports main-title playback and optional menus. DVD ISO supports title playlists for local, network, and fully cached sources. |
| 🕘 Favorites & History | Browse favorites, resume playback, and recently played items by source. Import and export selected categories of metadata and personal states. |

Right-click a title, season, or resource cover and select **Edit Metadata...** to edit text, choose scraped images, or import local images or image URLs. Customizations are saved locally and automatically protected from being overwritten. Individual fields can be restored to their source values. By default, editing a resource affects only the current version.

For TV series, **Episode mapping** shows each file's current and target season and episode numbers. Edit a row directly, or filter the files, Shift-select a range or select all results, and use **Batch numbering** to set the target season and starting episode. Open the metadata editor from an episode to locate its file in the list. Review your changes, then click **Save** at the bottom to apply them together.

The interface supports Simplified Chinese, Traditional Chinese, Japanese, and English. OpenList/AList can be accessed through WebDAV. Features such as search and recovery depend on server capabilities.

Enable **Tray mode** under **Settings → General → Window behavior**. After saving, the close button in the title bar or taskbar preview hides the window in the Windows system tray while scheduled library scans continue. Double-click the tray icon to restore the window. The right-click menu offers standard scanning, full-speed scanning, settings, and exit. A standard scan runs in the background. A full-speed scan opens the main window for confirmation. The tray menu's settings command is disabled while a library task is running.

## Quick Start

1. Download the Windows x64 installer (`.setup.exe`) from the project's [Releases](../../releases) page and follow the setup wizard. Alternatively, extract the portable package (`.portable.zip`) and run `streampath.exe`.
2. Open **Settings → Playback settings → Player** and select your player executable. MPV is recommended.
3. Add a media source:
   - **WebDAV:** Click Add under **Folders → Network Storage**, select WebDAV as the source type, and enter a name, server address, and account credentials. You can optionally specify a default directory. Leave the password blank if the server allows it.
   - **Local Folders:** Add a directory under **Folders → Local Folders**.
   - **SMB, FTP/FTPS, NFS:** Select the corresponding protocol in the same **Add Network Storage** dialog and enter the protocol address and credentials. Configure the SMB domain, NFS version, and UID/GID as needed.
   - **Jellyfin, Emby:** Add a server and account under **Folders → Media Servers**. Choose **Separate library** for a server entry at the top of the film library, or **Include in main library** to browse the server's titles and libraries alongside your other sources.
4. Open **Folders**, navigate to your media directory, and click a video, audio, or STRM file to play it.

Supported media formats depend on the configured player. When playing STRM files hosted on OpenList, enabling **Enable Signing** in the corresponding storage settings is recommended.

Under **Settings → Playback settings → Player launch arguments**, enter one launch argument per line. The `{url}`, `{subfile}`, and `{start}` placeholders are supported. By default, arguments are injected for every playback session. Disable **Always inject** to apply arguments by category, such as enabling Anime4K upscaling for anime only. Selective injection uses library metadata to identify anime, movies, and TV series. Playback without metadata receives no category-specific arguments. For syntax, examples, and troubleshooting, see [Category-Based Injection of External Player Launch Arguments](docs/外部播放器启动参数分类注入.md).

**Embedded video playback** is available under **Settings → Playback settings → Player** and is off by default. Enable it and save to play compatible MPV video in the StreamPath playback page using your existing MPV configuration and plugins. Incompatible players, audio, and disc menus use a separate window. You can move playback into a separate window, and closing StreamPath normally lets the player keep running.

During embedded playback, press `Ctrl+Alt+M` to open the window menu. Use the mouse or the Up and Down arrows with Enter, and press Esc to close it. The menu offers fullscreen, maximize and restore, minimize, move to a separate window, and end playback. Compatible uosc installations provide the menu style. StreamPath uses its built-in menu when uosc is unavailable. In windowed mode, right-click the top edge to open the Windows system menu. If the shortcut is already in use, StreamPath keeps the existing binding and shows a notice. Under **Settings → Playback settings → Embedded player menu shortcuts**, you can change the keys for opening, moving up or down, confirming, and closing. Saved shortcuts apply to new playback sessions. Custom navigation keys use the built-in menu.

Under **Settings → Playback settings → Player**, click **Manage MPV settings** to edit local options, profiles, keyboard shortcuts, plugin configuration, and source files, as well as to enable or disable scripts and reorder shader references. **MPV options** offers form, source, and split views with a searchable local option catalog. **Configuration tools** can locate declarations across files and manage and compare profile blocks. **Shortcuts** offers a binding list, a menu tree, and a source editor. You can record keys, preview commands, check for conflicts in the same section, and batch enable, disable, or delete bindings. Use the menu tree to move and reorder static menu items. Text edits stay in each file's draft until you choose **Save file** or press Ctrl+S. **Changes** shows diffs and lets you restore earlier versions. Saved changes take effect the next time MPV starts.

In **Configuration schemes**, register an existing folder and an optional startup profile. Preview startup argument changes or run static diagnostics to jump to a source line. Return to Settings and choose **Save all configurations** to apply your choices to new MPV video and disc playback sessions. Automatic matching is off by default. When enabled, the category assignment takes priority, followed by the manual default and then the original player settings.

Under **Static diagnostics**, choose **Validate one option** to check whether MPV parses a supported value. In **Independent preview playback**, choose a scheme and a local video, then select the saved configuration or current file drafts. Review the file sources before starting the separate window. The playback panel shows status and logs and provides a stop button.

On Windows, use **Local scripts** or **Shaders** to choose a file or folder, or drop items from File Explorer into the import area. Review the source, destination, and name conflicts before confirming the copy. Imported scripts start disabled, and you can choose whether to copy an associated configuration file. To use an imported shader, insert it at the desired position in the selected configuration and Profile, then save the file.

## Installation & Software Updates

The installed version uses `%LOCALAPPDATA%\Programs\StreamPath` as its default installation directory. It is available only to the current Windows user and does not require administrator privileges. You can change the installation directory or create a desktop shortcut. Uninstalling does not delete user data.

Go to **Settings → General → Software Updates** to view the version or check for updates manually. The application also checks official Releases on startup and downloads a compatible installer or portable package in the background. Once the download is complete, click **Restart to Update**. Finish playback, scanning, and import tasks first; the application saves its state and restarts.

Updates preserve the current copy's data. Installed and portable versions use separate data directories, and data from other copies is not migrated automatically. Older versions must first be upgraded manually. Automatic updates are unavailable if a Release lacks the required manifest or a matching package.

## Getting Started with the Media Library

1. Add media sources first. **Main library** includes enabled directories and servers set to join it. Use the dropdown at the top to open separate server libraries.
2. Open **Folders → Film library** and add a movie, TV, or mixed directory. Choose **Mixed** if the directory contains both movies and TV series.

   Use **Edit film folder** to change an existing directory to **Mixed** in place and retain its cataloged titles, episode mappings, and playback history. Local and WebDAV directories also support metadata reading, write-back, and read-only settings.
3. Click **Scan manually**, then browse your titles once the scan finishes. If there is no exact match and a reliable approximate match exists, StreamPath adds the title to the library and shows the current match under **Needs attention**. Choose **Confirm match** or **Correct work match** to review it.
4. To retrieve TMDB metadata, save and verify a **Read Access Token** in the media library settings. You can still scan and play content without a token.

The top of **Folders → Film library** shows catalog statistics for enabled directories. **TV Episodes** counts individual episode entries. **TV Series** counts distinct series. **Movies** includes regular movies, ISO, and BDMV. **Other** counts unrecognized entries. The totals count each version of a movie or episode separately and each TV series once. Disabled directories and missing resources are excluded. Statistics update automatically after scans or changes to directory enablement.

The media library poster wall can be sorted by title, date added, year, or TMDB rating. Use the control next to the sort field to switch between ascending and descending order. Titles without a year or rating are placed last when sorting by those fields.

The media library identifies content from filenames and directory structures. It does not read media file contents or probe technical details such as duration and tracks. Including season and episode numbers in filenames improves classification accuracy.

**Special Episodes** for TV series and **Bonus Videos** for movies support category badges and filters. Open **Extra category** under **Settings → Film library → Scanning & recognition** to edit category names and aliases or add custom categories. Use **Change Special Feature Type** in a resource's right-click menu to correct its category manually, or select **Auto Detect** to restore automatic classification. SCAN/CD-type directories are excluded from video resource classification.

For category descriptions, instructions, and naming examples, see the [Special Features Classification Guide](docs/特典分类系统使用指南.md).

Under **Settings → Film library → Scanning & recognition**, enter comma-separated names in **Excluded folder names** and save. Fuzzy mode matches keywords and exact mode matches full folder names. Both are case-sensitive. StreamPath skips matching folders and their subfolders and removes them from the catalog on the next scan or scrape. Clear the names and scan again to restore them.

The toggle on each directory card enables or disables that media library. When disabled, its associated titles, collections, and source entries are hidden and excluded from playback, episode transitions, and scheduled scanning. Personal records are preserved and restored when the directory is re-enabled. Automatic scans run once per day by default, with a minimum interval of six hours, and only while the application is idle. You can also scan a specified subdirectory.

**Full-speed scan/scrape** on a directory card supports full scans, incremental scans, scans of selected directories, and standalone metadata scraping. **Scan multiple sources** also offers a full-speed mode. This works with local, WebDAV, SMB, FTP, and NFS sources. Before each run, acknowledge the risk of cloud storage restrictions and high resource usage. Full-speed mode is available when playback and other scan or scrape tasks are idle. You can pause or cancel from the full-speed window, or close StreamPath to save progress. To resume or discard a paused task, open **Film library task progress** under **Folders → Film library**. The same panel lets you cancel standard scanning and scraping independently and keeps results already added to the library. Jellyfin and Emby use server synchronization.

**Local Metadata Mode** prioritizes existing NFO files and posters and suspends automatic online matching. Network mode falls back to local metadata if online information is unavailable. Write-back is disabled by default and can be enabled in source settings. Read-only sources and media servers do not write files back; FTP/FTPS does not support write-back. Existing files are preserved.

Right-click a title to add it to a collection or create a new one. Use the management page to edit a collection's name, cover, and members. Deleting a collection removes its grouping while preserving the media. TMDB movie franchises appear when at least two titles in the franchise are in the library. Jellyfin and Emby collections refresh with their servers. Open daily picks or collections in the **Movie Showcase** to play titles or view their details. Use the upper-left back button to return. The showcase uses title artwork as its background. Cast and crew portraits open their works in the current library. **Daily Picks** displays up to ten titles in a fixed order for that day. **Adaptive logo scaling** under **Settings → Film library → Display preferences** lets transparent logos resize to fit their content. By default, logos are centered at their standard size.

**Series works** at the bottom of a title's details shows confirmed members from TMDB movie collections already in your library. Right-click a title and choose **Manage work relationships** to link movies or TV series and optionally add them to a series. Open the series and drag the posters to change their display order. Right-click a poster and select **Manage work relationships** to view links or restore release order. Visibility and source filtering are under **Settings → Film library → Work relationships**.

Enable discovery in **Settings → Film library → Work relationships** to look up public title IDs on Wikidata for your library or a selected media source. Review candidates and their evidence in the same settings group. Saved evidence remains available offline, and clearing the cache preserves manual links, dismissals, and guides. Choose **Download Bangumi relationship data** to install the archive and title mappings. Once installed, discovery can find anime relationship candidates offline for manual review.

Right-click a title, season, or resource cover to create a playlist or add it to an existing one. For titles available from multiple sources, select a source first. Each playlist is tied to one source but can contain both movies and TV episodes. Title- and season-based playlists automatically append new episodes, and members can be reordered or removed manually.

Click **Playlists** in the media library toolbar to open the management page. After opening a playlist, the information bar at the top shows its cover, source, number of entries, and number of titles, along with **Play All**, **Shuffle**, and **Loop** controls. Single-click an entry to select it; double-click or click the play button to start playback. Drag the handle to reorder entries. Menus allow you to remove members, rename playlists, or delete playlists. Unavailable resources remain listed.

Right-click a playlist or individual episode cover to refresh metadata, update watched status, or add it to another playlist. Duplicating a playlist preserves its members and order; duplicating an episode copies only that entry. Adding to an existing playlist skips duplicates. Episodes are sorted by air date or season and episode number, while manual ordering is preserved.

Custom playlists require MPV and support videos in the library, STRM files, and videos that media servers allow to be played directly. New playback sessions use the current playlist order. **Shuffle** creates a shuffled order for the current session. With **Loop** enabled, playback returns to the first available entry after the last entry finishes. Resume playback restores the order captured at the start of the session. Jellyfin/Emby playlists are read-only, but can be copied into editable custom playlists.

Right-click a title, season, resource, playlist, or Continue Watching cover and select **Cache Video...**. Confirm the version, associated files, total size, and destination directory before downloading. Playback prioritizes local files when a complete cache is available. Caching an ISO downloads the entire disc image; caching a BDMV downloads the entire disc directory. Sources must supply file size and version information sufficient for safe resumable downloads. If storage space is insufficient, the entire batch will not start.

The default directory is `stream_path_data/video_cache/`. Change it under **Settings → Cache & storage → Offline videos**, or choose a destination for the current download in the confirmation dialog. The circular download button expands to show progress, speed, and pause and resume controls. Downloads pause automatically during online playback, and closing StreamPath preserves resumable progress. You can delete downloads from the management screen in Settings. Standard cache cleanup and library exports preserve downloaded video files.

The details page offers **Start Playback** or **Resume Playback**; TV series start at S01E01 by default. The Continue Watching and Recently Played menus let you refresh status or mark items as watched. Right-click an empty area of the media library and select **Refresh Playback Status** to refresh playback sessions together. Resume playback advances automatically when a next episode exists. Duration is taken from probe results when available, otherwise from official metadata.

On a TV series details page, use the selector beside the play button to choose a default version for the whole series, or the selector on the right of each season to choose a version for that season. Choices persist after restarting the application. Reselecting a series-wide version applies it to all seasons. Mapped regular episodes appear only once; episodes missing from the selected version are hidden. You can manually switch versions when one is temporarily unavailable. Use **Confirm Version Assignment** to name duplicate files that cannot be distinguished automatically.

After switching versions, click Play again to apply the change. Resume playback uses progress saved for that specific version. With automatic season transitions enabled, if the next season needs another source, MPV exits first. The main application then prompts **Continue Playback** or **Play Later**, and restarts the player only if you choose to continue.

StreamPath can load external audio tracks automatically for regular video files on local storage, WebDAV, SMB, FTP, and NFS. Place a track such as `Movie.Mandarin.flac` in the same folder as `Movie.mkv`, then select it from MPV's audio track menu after playback starts. **Auto-load external audio** is enabled by default under **Settings → Playback settings → External media files**.

Blu-ray ISO/BDMV and DVD ISO support external `.ass`, `.ssa`, and `.srt` subtitles. First enable **Automatically load external subtitles, fonts and LRC** under **Settings → Playback settings → External media files**. Then open **Disc external subtitles** from Folders or the playback bar, or **Blu-ray external subtitles / DVD external subtitles** from the title selection window. For each title, choose **Auto Suggest**, **Do Not Use External Subtitles**, or a specific file. See [External Subtitle Naming and Usage for ISO and BDMV](docs/ISO与BDMV外挂字幕命名与使用.md) for naming conventions, directory locations, and matching rules.

Under **Settings → Playback settings → Playlists**, enable **Insert specials by decimal episode number** (off by default) to place specials such as Episode 11.5 between the corresponding regular episodes in implicit playlists. StreamPath uses the decimal episode number in the special's metadata title. If the season is unclear or the episode number falls outside the season's range, the list uses air-date order. Save and start playback again to apply the setting. Custom playlists follow their saved order.

**Implicit Playlist Episode Limit**, in the same settings category, defaults to 2 (the current episode and the next). Set it from 2 to 10 to control how many episodes are loaded into MPV at once. Higher values reduce delays between episodes but prefetch more episodes and consume additional network and cache resources. Changes apply to newly started or newly taken-over sessions after saving. Traditional full playlists are unaffected.

**Spoiler Protection** can be enabled in media library settings. Covers and descriptions of unwatched titles are masked; **Reveal Spoilers** temporarily removes the mask. Marking a title as unwatched restores it.

Under **Settings → Film library → Display preferences**, enable **Show season and video counts** to add counts to the second line on title covers, such as `2023 · 2 Seasons` or `2023 · 2 Items`. Movie resources include regular video files, STRM, ISO, and BDMV. The default setting shows only the year.

Import or export ZIP backups in the media library settings. Backup files are saved in the `stream_path_data/` root directory. During import, select categories and source mappings. Conflicts preserve local data, and repeated imports do not create duplicates. Backups exclude passwords, active players, temporary playback URLs, and custom playlists. Watched status cannot be imported during playback.

Under **Settings → Appearance → Font & accent color**, choose and save an accent color. The options are blue, cyan, green, lime, yellow, orange, pink, magenta, purple, and white, with blue as the default. White appears white in dark mode and uses a distinguishable neutral color in light mode.

## Compatibility & Data Storage

- **Operating System:** Windows 10/11 x64.
- **Player:** MPV is the primary supported player. Other external players can also be used for video and audio via configurable player argument templates.
- **Blu-ray and DVD:** Supports title playback for unencrypted Blu-ray and optional native HDMV/BD-J menus; menu compatibility depends on the selected MPV build. Java for BD-J is bundled with the application, so system-wide Java configuration is unnecessary. Remote menu playback requires installing the bundled WinFsp. DVD ISO uses title playlists; DVD menus and CSS decryption are not provided. Network playback requires random-access Range reads and resource version validation. AACS/BD+ decryption is not supported.
- **Portable Data:** Settings, cache, and playback history are stored by default in `stream_path_data/` alongside the executable.
- **Installed Version Data:** Settings, cache, and playback history are stored in `%LOCALAPPDATA%\StreamPath\stream_path_data\`, separate from the installation directory.
- **Media Servers:** Supports direct playback and synchronization of progress and watched status. Transcoding, live streaming, and remote control are not provided. Offline records are synchronized after reconnecting.
- **Network Protocols:** Playback sources must support random reads. Unsupported sources produce an explicit warning rather than downloading the entire media file. See the Blu-ray support details above.

## Warning

This project only manages and plays media provided by users. It does not provide any media content. Movies in the demonstrations are shown solely to illustrate media metadata.

For more details about architecture, protocols, and compatibility, see [Technical Details & Compatibility](docs/PROJECT.md).

## Contributors

<table>
  <tr>
    <td align="center" width="50%">
      <a href="https://github.com/Yufuxk"><img src="https://github.com/Yufuxk.png?size=160" alt="Yufuxk's GitHub avatar" width="120" height="120"></a>
      <br>
      <a href="https://github.com/Yufuxk"><sub><b>Yufuxk</b></sub></a>
    </td>
    <td align="center" width="50%">
      <a href="https://github.com/AgentEric001"><img src="https://github.com/AgentEric001.png?size=160" alt="AgentEric001's GitHub avatar" width="120" height="120"></a>
      <br>
      <a href="https://github.com/AgentEric001"><sub><b>AgentEric001</b></sub></a>
    </td>
  </tr>
</table>
