# X100Fer

Fast, minimal iOS & macOS Wi-Fi photo transfer client for the **Fujifilm X100F** (and other X-Processor Pro / legacy Fujifilm Wi-Fi cameras) built directly on Fujifilm's PTP/IP-USB protocol (`192.168.0.1:55740`).

## Why X100Fer?
- **Pins sockets to Wi-Fi (`Network.framework`)** so iOS cellular data never hijacks or stalls connections to the camera's no-internet AP (`192.168.0.1`).
- **Newest-first lazy thumbnail grid** with fast gallery mode (`0xD227 = 0` while browsing, toggled to `1` only for full-res downloads).
- **Direct 1 MiB `GetPartialObject` chunk streaming** with live MB/s throughput readout.
- **Saves directly to iOS Photos** (`PHPhotoLibrary`) preserving full EXIF & Fujifilm Film Simulation MakerNotes, optionally filed into an **X100Fer** album.
- **Zero telemetry, zero location prompts, built for SideStore** via automated GitHub Actions `.ipa` builds.

## Installing on iPhone with SideStore
1. Open the **Actions** tab on GitHub, select the latest **Build X100Fer iOS (.ipa)** run, and download the **`X100Fer-iOS-IPA`** artifact (unzip to get `X100Fer.ipa`).
2. Import `X100Fer.ipa` in **SideStore** on your iPhone (or install via Sideloadly).
3. On your iPhone:
   - Enable **Settings → Privacy & Security → Developer Mode** (once).
   - Trust your Apple ID under **Settings → General → VPN & Device Management** (once).
   - Join your X100F's Wi-Fi network in iOS Settings (set **Private Wi-Fi Address → Off** for the camera SSID if pairing stalls).
4. On your X100F:
   - Set **SET-UP → CONNECTION SETTING → WIRELESS SETTINGS → RESIZE IMAGE FOR SMARTPHONE (3M) → OFF** for full-res 24 MP JPEGs.
   - Start **WIRELESS COMMUNICATION** (Browse Camera / Send), open **X100Fer**, tap **Connect**, and press **OK** on the camera if prompted.

## Testing & Benchmarking from macOS CLI
You can test directly against your X100F from macOS (no Xcode required — works with Swift 5.7+ Command Line Tools on macOS 12+):

```sh
./scripts/build-cli.sh
./build/cli/x100fer-cli info --verbose
./build/cli/x100fer-cli list --limit 10
./build/cli/x100fer-cli download --latest 3 --out ./downloads
./build/cli/x100fer-cli bench
```

*(On Macs with full Xcode installed, `swift test` and `swift run x100fer-cli ...` also work directly.)*

## Protocol Credits
Fujifilm PTP/IP-USB wire framing (`0x52`-byte `InitCommandRequest`, `0x8F53E4F2` version word, USB-style bulk containers over TCP `55740`, `0xD212` event polling, and `0xD227` exact-size toggle) informed by [`petabyt/libfuji`](https://github.com/petabyt/libfuji) and [`petabyt/libpict`](https://github.com/petabyt/libpict).
