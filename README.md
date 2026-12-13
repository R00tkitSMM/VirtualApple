# VirtualApple

VirtualApple creates and runs macOS virtual machines on Apple silicon using the [Virtualization framework](https://developer.apple.com/documentation/virtualization). This Xcode project targets macOS 26 or later.

## VM library

Open a `.vmapple` bundle in Finder or choose **File → Open**. VirtualApple shows the overview and keeps the VM stopped until you choose **Run**. When you open the app on its own, it returns to the last selected VM in Recent VMs. Clearing history leaves the VM files intact.

![Boot and debug settings for an example virtual Mac](Docs/BootDebug.png)

- **New** creates a bundle. Review the hardware, then choose **Install** and select a compatible macOS IPSW restore image.
- **Hardware** lets you change CPU cores, memory, display size, Retina scaling, automatic resizing, networking, audio output and system shortcuts.
- **Boot & Debug** lets you select macOS, macOS Recovery or DFU, enable a local GDB debugger, set the port and request halts on panic or at either iBoot stage. Use **Save Changes** or Command-S while stopped. Hardware and Boot & Debug save separately and keep drafts with their VM.
- **Sharing** saves changes immediately. You can turn sharing off without forgetting the folder.
- **Activity** shows the last 40 events for the loaded VM. **Copy Log** includes underlying error details and may include local file paths.
- Closing a guest window keeps the VM running. Use **Show** to bring it back, or use the power controls to pause, resume or request shutdown.

## Boot and debugging

Startup settings apply after installation and persist until changed. Existing bundles retain their boot and debug settings. Debugging defaults to off and uses localhost only. Choose a port from 1 through 65535. VirtualApple remembers your last custom port when you turn debugging off.

[macOS Recovery](https://developer.apple.com/documentation/virtualization/vzmacosvirtualmachinestartoptions) uses a public startup option. DFU, the debugger and the halt controls rely on private framework interfaces. macOS can reject these options at startup even after validating the configuration. If that happens, use **Run Once Without Debugging** in Boot & Debug to skip the debugger and all halts for one launch. This keeps the selected startup mode and saved settings. To leave DFU, select **macOS** or **macOS Recovery** and save.

## Shared folder access

If an older bundle shows **Shared folder needs attention**, click **Choose Again** and select the original folder. Older versions saved the path alone. This build stores the macOS permission locally for each VM and checks it before starting or installing. Moving the VM bundle or opening it on another Mac may require selecting the folder again.

New folders start read-only. To let the guest change files on the host, choose **Sharing → Read and write**. Removing a share leaves the folder and its files on your Mac.

In a [macOS 13 or later guest](https://developer.apple.com/documentation/virtualization/shared-directories), use Finder’s **Go → Go to Folder** to open [the automatic mount](https://developer.apple.com/documentation/virtualization/vzvirtiofilesystemdeviceconfiguration) at `/Volumes/My Shared Files`.

## Build and test

Open `VirtualApple.xcodeproj` and run the VirtualApple scheme, or use Xcode’s command-line tools on an Apple silicon Mac.

```sh
xcodebuild -project VirtualApple.xcodeproj -scheme VirtualApple -configuration Release -derivedDataPath build build
Tests/run.sh
```

The app is under `build/Build/Products/Release/VirtualApple.app`. The test runner checks bundle compatibility, permissions, sharing device validation and library restoration using temporary data. Run `Tests/run.sh --boot` for additional sandbox tests that start and stop diskless EFI guests with a single shared folder. These tests require no installed VM or IPSW.

