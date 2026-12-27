<div align="center">

# RMN-Player

**A fast, OLED-tuned media player for Windows & Linux — built on `mpv` with a modern Industrial Minimal Home Dashboard, multi-source online archive, smart stream caching, and Persian subtitle tools.**

<p>
  <a href="https://github.com/RMNO21/RMN_Player/releases/latest">
    <img src="https://img.shields.io/github/v/release/RMNO21/RMN_Player?style=for-the-badge&color=8DA4C8&logo=github&label=Release" alt="Latest Release" />
  </a>
  <a href="https://github.com/FurqanHun/awesome-mpv#user-configuration">
    <img src="https://img.shields.io/badge/Featured%20in-Awesome--mpv-2b6cb0?style=for-the-badge&logo=awesome" alt="Featured in Awesome-mpv" />
  </a>
  <img src="https://img.shields.io/badge/Platform-Windows%20%7C%20Linux-1A1C21?style=for-the-badge&logo=linux" alt="Windows & Linux" />
  <a href="https://github.com/RMNO21/RMN_Player/stargazers">
    <img src="https://img.shields.io/github/stars/RMNO21/RMN_Player?style=for-the-badge&color=gold" alt="Stars" />
  </a>
  <a href="https://github.com/RMNO21/RMN_Player/blob/main/LICENSE">
    <img src="https://img.shields.io/github/license/RMNO21/RMN_Player?style=for-the-badge&color=475569" alt="License" />
  </a>
</p>

<br/>

<img src="docs/screenshots/dashboard.png" alt="RMN-Player Home Dashboard" width="90%" />

</div>

---

## Download & Install

> [!TIP]
> All official installers and packages are published on the [**Releases Page**](https://github.com/RMNO21/RMN_Player/releases/latest).

<table>
  <tr>
    <th align="center">Platform</th>
    <th align="center">Official Package</th>
    <th align="center">Highlights</th>
  </tr>
  <tr>
    <td align="center"><b>Windows (x64)</b></td>
    <td align="center">
      <a href="https://github.com/RMNO21/RMN_Player/releases/latest">
        <img src="https://img.shields.io/badge/Download-Windows%20Setup%20(.exe)-0078D6?style=for-the-badge&logo=windows" alt="Download Windows Setup .exe" />
      </a>
    </td>
    <td>Official Inno Setup wizard — <i>Next/Next</i>, custom <b>Install Location</b>, <b>Create Desktop Shortcut</b>, and <b>Set as Default Media Player</b>.</td>
  </tr>
  <tr>
    <td align="center"><b>Linux (Debian / Ubuntu)</b></td>
    <td align="center">
      <a href="https://github.com/RMNO21/RMN_Player/releases/latest">
        <img src="https://img.shields.io/badge/Download-Linux%20Package%20(.deb)-E95420?style=for-the-badge&logo=ubuntu" alt="Download Linux .deb" />
      </a>
    </td>
    <td>Native desktop integration, icon &amp; <code>StartupWMClass</code>, auto-seeds user config on first launch: <code>sudo apt install ./rmn-player_3.4.0_amd64.deb</code></td>
  </tr>
</table>

### One-Line Installers

**Windows (PowerShell):**
```powershell
irm https://raw.githubusercontent.com/RMNO21/RMN_Player/main/rmn-installer.ps1 | iex
```

**Linux (Bash):**
```bash
curl -fsSL https://raw.githubusercontent.com/RMNO21/RMN_Player/main/install.sh | bash
```

> Updates inside the app work anytime via **`Shift+U`** or the **Update** button on the Home Dashboard.

---

## Custom Archive Sources & Disclaimer

RMN-Player is a general-purpose open-source media player built on `mpv`. It does **not** host, provide, bundle, or endorse any copyrighted media or third-party streaming sources.

- **Existing users:** Updating **never deletes or overwrites** your existing local `archive-sources.json` or cache.
- **Import local sources:** Use **`Stream & Cache` → `Import Archive Sources`** inside the app to select your own `archive-sources.json` file (see `config/archive-sources.example.json` for the schema).
- **No source? More info:** [https://t.me/RMNT21](https://t.me/RMNT21)

---

## Screenshots

| Home Dashboard | Unified Online Archive Search | Overlay Menu |
| :---: | :---: | :---: |
| <img src="docs/screenshots/dashboard.png" alt="Home Dashboard" /> | <img src="docs/screenshots/archive-search.png" alt="Online Archive Search" /> | <img src="docs/screenshots/player-menu.png" alt="Overlay Menu" /> |

---

## Key Features

| Feature | Description |
| :--- | :--- |
| **Industrial Minimal Home Dashboard** | Clean startup screen with your logo, hero last-played thumbnail (zero-bandwidth frame capture), smart **`Next Episode`** button, scrollable history with keyboard navigation (`↑/↓/Enter`), and one-click row deletion. |
| **Unified Multi-Source Online Archive** | Search movies &amp; TV series (`Ctrl+F`) across cached and live sources simultaneously with typo-tolerant matching, **`All / Movies / Series`** filtering, automatic mirror refresh from GitHub, and silent cross-provider failover. |
| **Discover &amp; `NEW EP` Badges** | Lightweight **`Discover`** tab on the Home Dashboard with a 5-card GPU-scaled poster carousel (**New Movies**, **Updated Series**, **Top Rated IMDb**), year filter, and automatic **`NEW EP`** badges for your watched series. |
| **Smart Season Playlists &amp; Deduplication** | Automatically loads clean full-season playlists (one entry per episode matching your chosen quality, codec &amp; audio), persists playlists across restarts, and shows a minimal 15-second **`Next episode`** countdown. |
| **Smart Progressive Stream Cache** | Saves bandwidth with `curl -C -` progressive caching (**Network Saving** default &amp; **Space Saving** modes), fast `HTTP 404` rejection, instant hot-switching when seeking past downloaded bytes, and cache size/clear controls. |
| **Smart Subtitles &amp; Persian Downloader** | Auto-attaches matching `.srt`/`.ass`/`.vtt` subtitles from HTTP directories, includes a built-in OpenSubtitles Persian/English downloader, and persists font, size, and position across sessions. |
| **Picture &amp; Audio Profiles** | Switch between **OLED Punch** &amp; **Neutral / Reference** video profiles and **Studio Clarity**, **Neutral / Raw**, or **Night Mode (Dialogue Boost)** audio profiles right from the menu. |
| **Low Battery Mode, Sleep Timer &amp; PiP** | Minimal Low Battery toggle reduces GPU/CPU/thumbnail overhead; built-in Sleep/Shutdown timer (timed or after episode); one-key **Mini-Player / PiP** (`Ctrl+P`). |
| **Dual EN / FA Shortcuts &amp; Middle-Click** | All keybindings work on both English and Persian keyboard layouts, plus **middle-click** (`MBTN_MID`) toggles fullscreen. |
| **Optimized Timeline Previews** | Fast hover thumbnails via `thumbfast` tuned to run on demand (`spawn_first=no`, `160x160`, auto-exit after `30s` idle) with zero zombie workers. |
| **OLED Pipeline &amp; Ambilight** | Native `gpu-next` 10-bit dithered rendering, `libplacebo` debanding, `CAS.glsl` sharpening, and organic 2D ambient blur/fill for letterbox bars. |

---

## Keyboard &amp; Mouse Shortcuts

| Action | Shortcut (EN / FA) |
| :--- | :--- |
| Play / Pause | `Space` |
| Fullscreen | `Enter` / Double-Click / **Middle-Click** |
| Seek ±3s / ±30s | `←` `→` / `Shift+←` `Shift+→` |
| Next / Previous Episode | `Ctrl+→` / `Ctrl+←` |
| Volume / Mute | `↑` `↓` / Scroll Wheel / `M` (`ئ`) |
| Online Archive Search | `Ctrl+F` (`Ctrl+ب`) |
| Open URL / Stream Online | `U` (`ع`) |
| Paste &amp; Play Stream | `Ctrl+V` |
| Open Local File | `O` (`خ`) |
| Overlay Menu | Right-Click / `` ` `` |
| Playlist / Chapters | `F8` / `F9` |
| Subtitles / Toggle / Delay | `C` (`ز`) / `V` (`ر`) / `Z` `Shift+Z` (`ظ`) |
| Subtitle Position / Size / Reload | `Alt+↑` `Alt+↓` / `Alt+=` `Alt+-` / `Alt+S` (`Alt+س`) |
| Audio Tracks / Delay | `A` (`ش`) / `X` `Shift+X` (`ط`) |
| Mini-Player / PiP | `Ctrl+P` (`Ctrl+ح`) |
| Ambilight / Deband / CAS Shader | `B` (`ذ`) / `D` (`ی`) / `P` (`پ`) |
| Loop Cycle (Off / Playlist / One) | `L` (`م`) |
| Check for Updates | `Shift+U` |

---

## Documentation

- [Architecture](docs/ARCHITECTURE.md)
- [Shader Pipeline Architecture](docs/SHADER_PIPELINE_ARCHITECTURE.md)
- [Subtitle Rendering Guide](docs/SUBTITLE_RENDER_GUIDE.md)
- [Troubleshooting](docs/TROUBLESHOOTING.md)
- [Contributing](CONTRIBUTING.md)
- [Security](SECURITY.md)

---

## License

Released under the [MIT License](LICENSE).

---

## Author, Dossier & Citation

[![DOI](https://zenodo.org/badge/DOI/10.5281/zenodo.25700013.svg)](https://doi.org/10.5281/zenodo.25700013)


- **Author:** [Raman Tondro (رامان تندرو / RMNO21)](https://rmno21.github.io/) — Computer Engineering @ Shiraz University
- **Official Project Dossier:** [RMN_Player Technical Dossier](https://rmno21.github.io/projects/rmn-player.html)
- **Verified Identities:** [ORCID](https://orcid.org/0009-0008-3052-1874) · [Wikidata (Q141601053)](https://www.wikidata.org/wiki/Q141601053) · [Google Scholar](https://scholar.google.com/citations?user=Imj4YjEAAAAJ) · [OpenAlex](https://openalex.org/A5168784691) · [YouTube (@RMNT21)](https://www.youtube.com/@RMNT21)

If you use or reference this project, please cite it using the repository's [`CITATION.cff`](CITATION.cff) file (GitHub's **Cite this repository** button).
