# ContainerBar

ContainerBar puts Apple's Linux containers in your Mac's menu bar. Click the box icon to see what's running, inspect a CPU spike, read a container's logs, or open a shell. If you keep containers on more than one drive, the same panel can show what's stored in each folder.

## Download

**[Download ContainerBar 1.0.0 for Apple silicon (ZIP)](https://github.com/bigwest60/ContainerBar/releases/download/v1.0.0/ContainerBar-1.0.0-macOS-arm64.zip)**

Use an Apple silicon Mac running macOS 26 or later with Apple's `container` CLI installed. Unzip the download, drag **ContainerBar.app** into **Applications**, and open it.

Version 1.0.0 is Developer ID signed and unnotarized, so macOS Gatekeeper may block the first launch.

<img src="docs/images/containerbar-panel.png" width="460" alt="ContainerBar showing three running sample containers with CPU and memory usage, and one stopped container.">

## Install from source

Use an **Apple silicon Mac running macOS 26 or later** with Xcode or the Xcode Command Line Tools installed. ContainerBar's deployment target is macOS 14, but its runtime dependency requires the newer system. [Apple container requirements](https://github.com/apple/container#requirements)

1. Install Apple's `container` CLI. With Homebrew, run `brew install container`. Apple also provides a signed installer. [Apple's installation instructions](https://github.com/apple/container#initial-install)
2. Clone this repository, build the app, and launch it:

   ```sh
   git clone https://github.com/bigwest60/ContainerBar.git
   cd ContainerBar
   ./build.sh --install
   ```

   This installs ContainerBar in `/Applications`. To try it directly from the checkout, use `./build.sh --run`. Running `./build.sh` by itself produces `build/ContainerBar.app`.
3. Click the box icon in the menu bar. If the runtime is stopped, click **Start services**. To open ContainerBar automatically when you sign in, click the gear and enable **Launch at login**.

If ContainerBar can't find the CLI, run `command -v container` in Terminal. Paste the resulting executable path into **Settings → container CLI** and click **Apply**. The setting persists across launches. Clear it and click **Apply** to restore automatic discovery.

## Work with containers

| In the panel | What you can do |
| --- | --- |
| Menu bar icon | See the running container count. A warning triangle flags repeated stops and restarts. |
| Container row | Check state, uptime, image, IP address, CPU, and memory. Start, stop, or delete a container, open a shell, or view and copy recent or boot logs. Right-click to copy its ID, image reference, or shell command. |
| Resource monitor | Hover over a row for CPU and memory charts, network rates, and disk I/O. Switch between **Recent** and **24 h**. The hourly activity strip counts only minutes the app observed. |
| Activity | Review recent starts, stops, and disappearances. ContainerBar retains a rolling day of activity across app restarts. |
| Images and disk space | Pull or delete an image, check free space, and see how much unused images occupy. Pin images you want to keep as a warm cache. Pinned images and the runtime's system image are excluded from the reclaimable estimate. |

<img src="docs/images/containerbar-resource-monitor.png" width="460" alt="Hover monitor expanded on the running api container, showing recent CPU and memory charts, network rates, and disk I/O.">

In **Settings → General**, enable **Notify when a container exits** for stop and disappearance alerts. Log excerpts have their own opt-in because they can appear in lock-screen previews. Under **Runners**, you can tune the idle badge or enable **Auto-stop idle runners**. Auto-stop is off by default.

## View containers on multiple drives

Open **Settings → Folders to display → Add folders…** and select each Apple container **data root**. Choose the parent folder that contains `containers/`. ContainerBar remembers the folders across launches.

<img src="docs/images/containerbar-add-folders.png" width="380" alt="Folders to display in Settings, with Development and CI listed above the Add folders… button.">

The active runtime supplies live status, metrics, logs, and actions. Other stores appear under **Stored containers · read-only**, grouped by folder with each container's ID and image reference. Two stores can have a container with the same ID. Entries refresh every 30 seconds while the list is open, and the refresh button updates them on demand. **Remove** takes a folder out of the display list and leaves its files in place.

<img src="docs/images/containerbar-storage-folders.png" width="460" alt="One running container in Local storage, with four read-only containers grouped under the Development and CI folders.">

### Choose the folder for the next runtime start

Open **Settings → Container storage → Choose folder…**. **In use** shows the root reported by the running service. **Next start** shows the folder ContainerBar will pass to `container system start --app-root` the next time you click **Start services**. That folder also appears in the inventory when another store is active.

Choose an existing data root to use its containers, or an empty folder for a fresh store. Selecting a folder leaves the running service and existing files in place. **Use default** restores the CLI's normal startup behavior. Starts issued directly from Terminal use the arguments you supply there.

## Development and diagnostics

ContainerBar is a Swift package using SwiftUI and AppKit. From the checkout, run:

```sh
swift test                      # Run the unit tests
swift run ContainerBar --dump   # Print the active runtime's state and CLI errors
```

The dump is useful when the panel's container list looks unexpected. Before sharing it in a public issue, redact private image names, container IDs, IP addresses, local paths, and sensitive error text.

### Signing and distribution

For local builds, `build.sh` looks for a `ContainerBar Self-Signed` identity, then a Developer ID Application identity, and falls back to ad-hoc signing. A stable signing identity helps macOS recognize rebuilt copies when applying permissions such as removable-volume access. Run `./Scripts/make_signing_identity.sh` to create a local identity, or set `CONTAINERBAR_SIGN_IDENTITY` to select an existing one.

To prepare a downloadable build, install a Developer ID Application certificate and save your notarization credentials in Keychain. Run the first command once per Keychain profile:

```sh
xcrun notarytool store-credentials CONTAINERBAR_NOTARY
CONTAINERBAR_NOTARIZE=1 ./build.sh
```

The script signs with hardened runtime and a secure timestamp, submits to Apple, staples and validates the ticket, and checks Gatekeeper acceptance. Distribute the resulting `build/ContainerBar.app`. Set `CONTAINERBAR_NOTARY_PROFILE` if your Keychain profile has a different name.

## License

ContainerBar is **source-available**. You can use it at home or at work, modify it, and share copies for free under the [ContainerBar license](LICENSE).

**Selling ContainerBar requires a separate, signed, paid agreement with William Cropper.** This includes selling a modified version or supplying the app as part of a paid product, subscription, or service. Using it internally for paid work is free. To discuss fees and terms before distributing, [open a licensing inquiry](https://github.com/bigwest60/ContainerBar/issues/new).

Copies previously distributed under MIT retain the rights granted by that license.
