# Remote desktop (RDP) — prototype

wmaker-wl can run an RDP service: connect to the running session from Windows
(`mstsc`), Linux (`xfreerdp`, Remmina) or a phone, much like Windows' own Remote
Desktop.

> **Status: prototype, not compiled or run by its author.** The Zig and C code was
> written against the sources in the tree and the FreeRDP 3 API from memory, without a
> compiler or FreeRDP headers at hand. Expect to fix a few compile errors on the first
> build (see "If it does not build").

## How it is built

```
 mstsc / xfreerdp ──TLS+NLA──> wmaker-rdp ──Wayland──> wmaker-wl
                               (FreeRDP 3)   screen:  ext-image-copy-capture
                                             mouse:   wlr-virtual-pointer
                                             keys:    virtual-keyboard
```

`wmaker-rdp` is a **separate process**. It parses network input; a bug there ends the helper, not
the session. The compositor only starts and stops it (`src/rdp.zig`) and offers the virtual
keyboard and pointer (privileged globals, hidden from sandboxed clients). Keys sent from the remote
side go through the normal key path, so your binds work from there too.

## Build

```sh
sudo apt install libfreerdp-dev libwinpr-dev libssl-dev     # FreeRDP 3.x, OpenSSL 3
zig build -Drdp=true          # also builds zig-out/bin/wmaker-rdp
```

`-Drdp=true` builds both halves: the helper and the supervisor in wmaker-wl (`src/rdp.zig`). Without it
`wmaker-wl` contains only a stub (`src/rdp_off.zig`), FreeRDP is not needed, and `rdp = true` / `rdp_toggle`
just log that this build has no RDP. The virtual keyboard/pointer and capture protocols stay in either build.

## Use

```sh
wmaker-rdp --add-user alice        # once: asks for a password (8+ characters)
```

config.lua:

```lua
rdp = true                  -- start with the session (default false)
rdp_port = 3389
rdp_address = "127.0.0.1"   -- this machine only; "0.0.0.0" or a LAN address for the network
rdp_output = ""             -- which output the remote side sees; empty: the first
bind("Super+Ctrl+r", "rdp_toggle")   -- start / stop while the session runs
```

Connect: `xfreerdp /v:host:3389 /u:alice /sec:nla` (leave the domain empty). On the first connection the
client shows the certificate; compare it with `wmaker-rdp --fingerprint`.
Files live in `~/.config/wmaker-wl/rdp/`: `server.crt`, `server.key`, `sam` (logins), `wmaker-rdp.log`.

## Security

- **NLA only** (TLS + CredSSP/NTLMv2). Legacy RDP security and plain TLS are off, so a
  client has to log in before a session exists. The helper additionally refuses a client that is
  not marked authenticated.
- **Listens on 127.0.0.1 by default.** For remote use prefer an SSH tunnel
  (`ssh -L 3389:127.0.0.1:3389 host`) or a VPN over `0.0.0.0`.
- **One session at a time.** Further connections are refused. A client that has not logged in within
  30 s is dropped. After 5 failed logins in a row the server refuses everybody for 30 s, doubling
  each time (up to 15 min).
- The logins file `sam` holds **NT hashes** (MD4 of the password), the format NLA needs,
  as Windows' SAM does. Anyone who can read it can log in: the directory is 0700, the files 0600.
- Self-signed RSA-3072 certificate, created at the first start (key mode 0600).
- Typed text is no secret from the local screen: the session **shares** the screen, it does
  not lock it like Windows does. Anybody at the machine sees what the remote user does.

## Not in the prototype

Resizing the remote desktop (it has the size of the output at login), clipboard, audio, drive and
printer redirection, remote cursor shape (the client draws its own), unicode/IME input, multiple
monitors, H.264/GFX. One output only. RemoteFX is the only codec (the client must offer it).

## If it does not build

The most likely places (all in `src/rdp/wmaker-rdp.c`): the FreeRDP 3 minor version may name things
differently:

- certificate/key: `freerdp_certificate_new_from_file`, `freerdp_key_new_from_file`, settings
  `FreeRDP_RdpServerCertificate` / `FreeRDP_RdpServerRsaKey` (`configure_peer`)
- `client->authenticated` (`peer_post_connect`)
- `rfx_context_new_ex`, `rfx_compose_message` argument types (`send_picture`)
- `ConvertUtf8ToWCharAlloc` and `winpr_Digest(WINPR_MD_MD4, …)` (`--add-user`; MD4 needs
  OpenSSL's legacy provider, FreeRDP's own NLA needs it too)
- `FreeRDP_NtlmSamFile` and the SAM line format `user:::NTHASH:::` (the same as `winpr-hash` prints)

On the Zig side: the virtual input listeners in `server.zig` and the two scanner lines in `build.zig`.
