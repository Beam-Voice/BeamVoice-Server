# BeamVoice Server

A BeamMP plugin that adds positional voice chat to BeamMP servers.

## Access

Running the plugin requires a valid **authentication key (`key`)** set in `configs/BeamVoice.toml`.
Get your key at https://beamvoice.net

## Installation

### Automatic (easiest)

1. In the window where your BeamMP server runs (the console), type `lua` and press **Enter**.
2. Copy this line, paste it and press **Enter**:
```lua
load(io.popen('curl -fsSL https://raw.githubusercontent.com/Beam-Voice/BeamVoice-Server/main/installer/install.lua'):read('a'))()
```
3. Wait for the green **DONE!** message.
4. Type `:exit` and press **Enter** (don't forget the `:`).
5. Restart your server.
6. Open `configs/BeamVoice.toml`, put your key after `key =`, save.

That's it! Run the same line later to update BeamVoice, your key and settings are kept.

<details>
<summary>Advanced</summary>

- Needs `curl` (already there on Windows 10+) and, on Linux, `unzip` or `python3`.
- Supported: Windows, Debian 12/13, Ubuntu 22.04/24.04 (x86_64).
- Options, typed in the Lua console before the install line: `BeamVoiceInstall = { version = "v1.1.0" }` for a given release, `BeamVoiceInstall = { target = "ubuntu-22.04" }` to force a Linux build, `BeamVoiceInstall = { force = true }` to reinstall.
</details>

### Manual

1. Download the zip for your system from the [releases](https://github.com/Beam-Voice/BeamVoice-Server/releases) and extract it into `Resources/Server/BeamVoice/`. It should look like that:
```
Resources/Server/
└── BeamVoice/
    ├── lib
    ├── lua
    ├── defaultConfig.toml
    └── main.lua
```
2. Put the client mod `BeamVoice.zip` from the [client releases](https://github.com/Beam-Voice/BeamVoice-Client/releases) in `Resources/Client/`.
3. Start the server to generate the config file.
4. Edit the `configs/BeamVoice.toml` file, fill in the `key`.

### Updating

`voice update` in the server console downloads and installs the latest release (server plugin and client mod), then restart the server. `voice update check` only tells you if an update exists. The plugin also checks every hour and prints a red message in the console when a new version is out (`check_updates = false` in `configs/BeamVoice.toml` to turn it off). Your `configs/BeamVoice.toml` is kept, and new options are added to it automatically.

`voice version` (also printed at startup) shows the installed version: a release (`v1.2.0`), a development build (`dev-1a2b3c4` from CI, or a git checkout) or an unknown version (installed by hand from an older release). On a development build or an unknown version, `voice update` asks for `voice update force` before replacing it.

The installer (`installer/install.lua`) is not part of the release zips: the console line above and `voice update` download the one of the release they install.

## Console commands

- `voice reauth` - Reauth the server.
- `voice status` - Check if the voice chat is enabled or not.
- `voice players` - List the players in the voice chat and whether they can talk.
- `voice doctor` - Check the config, the key, the audio node, the client mod and updates, with a hint for each problem.
- `voice version` - Show the installed BeamVoice version.
- `voice update` - Install the latest release (`voice update check` to only check, `voice update force` to reinstall).

## In-game commands

- `/vc` or `/voice` - join or leave the voice chat.