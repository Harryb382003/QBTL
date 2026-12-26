# 🧭 Find Torrent — Finder Quick Action for macOS

Version: 1.3 (Dec 2025)  
Compatible with: macOS 14+ (Sonoma, Sequoia)  
Workflow Type: Finder Quick Action (.workflow bundle)

---

## 🌟 Overview

Find Torrent adds a right-click Finder Quick Action that lets you instantly locate and open the matching `.torrent` 
file or folder.

- Works directly from Finder’s Quick Actions or the Services menu.  
- Uses `mdfind` to locate `.torrent` files by visible name.  
- Presents a clean AppleScript dialog to choose when multiple results are found.  
- Opens the torrent file with your default client.

---

## 📂 Project Structure

r_click_4_torrent/
├── Find Torrent.workflow/  
│   └── Contents/  
│       ├── Info.plist  
│       ├── document.wflow  
│       ├── QuickLook/Thumbnail.png  
│       └── Resources/background.color  
├── Find Torrent.sh  
├── GetFinderName.applescript  
├── TorrentDialog.applescript  
├── install.zsh  
├── uninstall.zsh  
└── README.md

---

## ⚙️ Installation

Run the installer from Terminal:

    # From the QBTL repository root
    cd macos/r_click_4_torrent
    ./install.zsh

What it does:

1. Copies all supporting scripts into  
   ~/Library/Application Support/Find Torrent  
2. Installs the workflow into  
   ~/Library/Services/Find Torrent.workflow  
3. Sets proper permissions and metadata.  
4. Registers the workflow with Finder and PlugInKit.  
5. Relaunches Finder to make the Quick Action available.

Once installed, you’ll see:  
Finder → Quick Actions → Find Torrent

---

## 🧩 Usage

1. In Finder, right-click a file or folder that represents a movie.  
2. Choose Quick Actions → Find Torrent.  
3. The script will:  
   - Search your drives for `.torrent` files with matching names.  
   - If multiple are found, display a popup list.  
   - On selection, open the torrent in your default torrent client.

---

## 🧼 Uninstallation

To completely remove the Quick Action and all support files:

    # From the QBTL repository root
    cd macos/r_click_4_torrent
    ./uninstall.zsh

This will remove:  
- ~/Library/Services/Find Torrent.workflow  
- ~/Library/Application Support/Find Torrent  
- Any related cached metadata.  

Finder will relaunch automatically.

---

## Local configuration

Finder v1.4 requires a Perlbrew interpreter in
`~/.config/qbtl/find-torrent.conf`. Set PERL_BIN to match your installed version. Finder reads the literal $HOME prefix without evaluating shell commands.

    PERL_BIN=$HOME/perl5/perlbrew/perls/perl-5.40.0/bin/perl

To override the default bundle ID
for an existing installation, use one line with no quotes or spaces.

    BUNDLE_ID=org.qbtl.find-torrent

Keep this file outside the repository. The scripts read it as data.

## 🛠️ Advanced Notes

- The workflow is a genuine Automator service, fully compatible with macOS metadata indexing.  
- Written in zsh for macOS Sequoia 15.x and later (bash fallback supported).  
- Uses mdfind (Spotlight index) for instantaneous search.  
- Requires Perlbrew with Perl 5.40 or newer and common::sense.

Optional file:  
Find Torrent.workflow/Contents/version.plist  
can be added to mirror Apple’s internal Automator metadata, but is not required.

---

## 🧠 Troubleshooting

Quick Action not visible?  
- Run `pluginkit -m | grep -i find-torrent` to check registration.  
- If missing, log out and back in to refresh Finder’s service cache.  

Finder doesn’t show it after reinstalling?  
- Run `killall Finder` to reload Quick Actions.  
- Ensure workflow permissions:  
  `chmod -R 755 ~/Library/Services/Find\ Torrent.workflow`

---

## 🧾 License

Released for personal use.
No warranty implied. Redistribution allowed with attribution.

---

“The best kind of automation is the one that stays invisible until you need it.”
