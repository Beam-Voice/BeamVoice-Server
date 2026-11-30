# BeamVoice Server

A BeamMP plugin that adds positional voice chat to BeamMP servers.

## Access

Running the plugin requires a valid **authentication key (`key`)** set in `configs/BeamVoice.toml`.
Get your key at https://beamvoice.net

## Installation (private beta only)

### Automatic (recommended)

In the BeamMP server console, type `lua` and press Enter, then paste this line:

```lua
load(io.popen('curl -fsSL https://raw.githubusercontent.com/Beam-Voice/BeamVoice-Server/main/installer/install.lua'):read('a'))()
```

It picks the build for your system (Windows, Debian 12/13, Ubuntu 22.04/24.04, x86_64), downloads it and the client mod from the latest release, checks their SHA-256, and installs them in `Resources/Server/BeamVoice/` and `Resources/Client/BeamVoice.zip`. Type `:exit` to leave the Lua console, then:

1. Restart the server: it creates `configs/BeamVoice.toml`.
2. Fill in the `key` in `configs/BeamVoice.toml`.
3. Restart the server again.

The same line updates an existing install to the latest release, your `configs/BeamVoice.toml` is kept.

Needs `curl` (built into Windows 10+) and, on Linux, `unzip` or `python3`. Options, typed before the install line: `BeamVoiceInstall = { version = "v1.1.0" }` for a given release, `BeamVoiceInstall = { target = "ubuntu-22.04" }` to force a Linux build, `BeamVoiceInstall = { force = true }` to reinstall.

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
5. Re-Start the BeamMP server.

## Console commands

- `voice reauth` - Reauth the server
- `voice status` - Check if the voice chat is enabenabled or not.

## In-game commands

- `/vc` or `/voice` - join or leave the voice chat.