<picture>
  <source media="(prefers-color-scheme: dark)" srcset="Resources/Logo/logo-dark.png">
  <img src="Resources/Logo/logo-light.png" alt="Walnut" width="236">
</picture>

**[walnutmac.tayyabx.com](https://walnutmac.tayyabx.com)**

A small macOS app that extracts and creates archives. Drop an archive on the window or the Dock icon, or open it from Finder, and its contents appear in a new folder next to it. Drop anything else, and Walnut offers to compress it.

## Install

With [Homebrew](https://brew.sh):

```bash
brew install --cask tayyab-ash/tap/walnut
```

Or download it from the [website](https://walnutmac.tayyabx.com) or the [releases page](https://github.com/tayyab-ash/walnut/releases/latest), and open the `.pkg` file. Apple hasn't checked Walnut, so macOS stops the installer until you allow it. Click Done, go to System Settings > Privacy & Security, scroll down and click Open Anyway.

Walnut needs macOS 13 or later. It never goes online, so it can't tell you about new versions. Homebrew can, with `brew upgrade`. What's new is in the [changelog](CHANGELOG.md).

## Build

You need a Mac with Xcode 16 or later. Nothing else has to be installed.

1. Build the bundled libraries. These download the pinned sources, check their SHA-256, and take about a minute. You only need to do it once.

   ```bash
   Scripts/build-libarchive.sh
   Scripts/build-7zip.sh
   ```

2. Open `Walnut.xcodeproj` and run, or build from the command line:

   ```bash
   xcodebuild -project Walnut.xcodeproj -scheme Walnut -configuration Release -destination 'generic/platform=macOS' -derivedDataPath build build
   ```

   The app ends up in `build/Build/Products/Release/Walnut.app`. It is universal (Apple Silicon and Intel) and runs on macOS 13 or later.

### Signing

The project signs without an Apple Developer ID ("ad hoc"), so macOS warns people before they install it. If you get a Developer ID, set your team and certificate on the Walnut target, remove the `--options=runtime` signing flag (Xcode adds Hardened Runtime itself once there is a real certificate), then archive and notarize.

## Using it

- **Make Walnut the default:** in Finder, select an archive, choose File > Get Info, pick Walnut under "Open with", then click Change All. Walnut never takes over a file type by itself.
- **Folder permission:** macOS doesn't let a sandboxed app write next to a file just because you opened it. Walnut asks once per folder and remembers. Allowing a parent folder covers everything inside it.
- **Look inside:** right-click an archive and choose Services > Browse with Walnut, or use File > Browse Archive… (⇧⌘O). Drag files and folders out to Finder, or select them and click Extract Selected…. Space previews a file, and ⌘F searches.
- **Compress from Finder:** right-click files or folders and choose Compress with Walnut…, which can be under Services or Quick Actions. If it's missing, move Walnut to Applications and open it once, then check System Settings > Keyboard > Keyboard Shortcuts > Services > Files and Folders.
- **What a drop does:** files with an archive extension are extracted. Folders, other files, and mixes of both open the New Archive window. Documents such as `.docx` are ZIP files inside, but are compressed like any other file.
- **Closing by itself:** if you start Walnut by double-clicking an archive or with Compress with Walnut, it closes when the job is done. If you open Walnut yourself, or start using its window, it stays open.
- **Keyboard:** ⌘O open, ⇧⌘O browse, ⌘N new archive, ⌘R show in Finder, ⌘. cancel, ⌘K clear finished, ⌘, settings, ⌘? help.

## Settings

Everything starts off, or set to how macOS and Walnut normally behave.

| Setting | What it does |
|---|---|
| Theme | System follows macOS. Light and Dark apply to Walnut only |
| Show the result in Finder | Opens Finder at the new folder or archive |
| Play a sound when everything is finished | One sound for the whole list |
| Keep Walnut open when finished | Stops Walnut from closing by itself after a job you started from Finder. Without it, Walnut still stays open if anything failed or needs reading |
| Allowed folders: Forget All | Withdraws every folder permission. macOS asks again next time |
| Double-click | Extracts the archive, or shows what's inside. Also applies to the Dock icon |
| Extract to | Next to the archive, or always in one folder |
| Skip the extra folder when it isn't needed | An archive that holds just one folder gives you that folder, not a folder inside a folder |
| Move the archive to the Trash afterwards | Only if everything was extracted |
| Format | What the New Archive window starts with. It also remembers the last one used |
| Compression | Fast, Normal or Smallest. In a test with 273 MB of source code, 7z took 4, 11 and 41 seconds and made 27, 17 and 16 MB |

## Extracting

| Format | Extracts | With a password |
|---|---|---|
| ZIP | Yes | Yes: classic ZipCrypto and WinZip AES |
| 7z | Yes | Yes, including encrypted file names |
| RAR4, RAR5 | Yes, including solid archives | Yes, including encrypted file names |
| ISO | ISO 9660, with Joliet and Rock Ridge names | n/a |
| TAR, TAR.GZ | Yes | n/a |

Walnut tries libarchive first. If that can't handle a 7z or RAR archive, 7-Zip takes over.

## Browsing

- Taking out a few files goes through the same checks as extracting everything. Nothing is replaced: a second `photo.jpg` becomes `photo 2.jpg`.
- A TAR.GZ has no list of its contents, so Walnut reads all of it first. In many 7z and some RAR archives, files are packed together, and getting one means unpacking the ones before it.
- Links that lead out of the item you take are left out, and Walnut says how many. A link by itself can't be taken out.
- 7z and RAR archives are always browsed with 7-Zip, because libarchive would have to unpack a whole 7z just to list it.
- The window only reads. It can't add, rename or delete files in an archive.
- Archives with more than 1,000,000 items can only be extracted.

## Creating

| Format | Password | Notes |
|---|---|---|
| ZIP | AES-256. File names stay visible | Without a password, opens anywhere |
| 7z | AES-256. Can also hide the file names | Usually the smallest, but slowest to create |
| TAR.GZ | No | Common on Linux |

- RAR can't be created. Its license allows that only to the makers of WinRAR.
- **ZIPs with a password may not open in Finder.** macOS's own `ditto` tool rejects AES in ZIP files; Walnut, 7-Zip and similar apps open them. Walnut doesn't offer the older ZIP encryption, because it is easy to break.
- The archive is built in a hidden folder and moved into place when it's complete. If the name is taken, it becomes "Name 2". Nothing is ever replaced.
- `.DS_Store` files are left out. So are links that lead outside the archive, pipes and sockets, and Walnut says how many. Archives with such links would be refused when opened again.
- File owners, extended attributes, Finder tags and resource forks aren't stored.
- Creating a 7z can use about 1 GB of memory, and less on Macs with less than 16 GB or with Fast compression.

## Known limits

- 7z and RAR4 don't record whether a password is right. If decrypting fails twice with the same password, Walnut says that either the password is wrong or the archive is damaged.
- Split archives (`.part1.rar`, `.001`, `.z01`) are recognised but not extracted.
- ISO images that keep their files only in UDF, such as Windows installers, are recognised but not extracted. Finder can open those.
- ZIPs that use less common methods, such as Zstandard, aren't supported.
- Plain `.gz` files that don't contain a TAR aren't supported.
- TAR and ISO store no checksums for file contents, so Walnut can't notice damage inside a file in those formats. It does notice truncation, and damage anywhere in a TAR.GZ.
- Resource forks, extended attributes, ACLs and file flags stored in an archive are dropped. `__MACOSX` folders in ZIPs are left out.
- On disks without hard links, such as exFAT, hard links become separate copies.
- Quarantine: every extracted item keeps the "downloaded" flag and the original event ID, but macOS replaces the name of the downloading app (such as Safari) and the time with Walnut's. A sandboxed app can't change that.

## Safety

Every archive is treated as hostile.

- Absolute paths, `..`, and links that lead outside the new folder make the whole extraction fail. Nothing is kept.
- Files are written to a hidden `.walnut-extract-…` folder on the same disk, then renamed into place. The rename can't replace an existing item. Failed and cancelled extractions are deleted. Leftovers from a crash are removed the next time you extract into that folder.
- Symlinks are created last, so nothing is ever written through one. Each is then followed step by step to check where it really leads.
- Walnut stops to ask when the output passes 2 GB and is more than 20 times the size of the archive, or passes 500,000 items. It measures real output, not what the archive claims. It always leaves 256 MB free.
- setuid, setgid and write access for other users are removed. Devices and pipes are skipped.
- Passwords are kept in memory only while an archive is being extracted, or until you close the window that shows its contents. They are never logged or saved.
- Previews are temporary copies in Walnut's own folder. They are deleted when you close the window, or at the next start if Walnut crashed.
- App Sandbox and Hardened Runtime are on. Walnut has no network access.

## Code

- `Packages/WalnutCore`: the engine. `CreationTask` makes archives, `ExtractionTask` opens them, and `ListingTask` reads what's in them. `ArchiveExtractor` is the protocol for decoders. A decoder only reads entries and passes them to `StagingArea`, which does all the checking and writing, so every decoder gets the same protection. They are tried in the order of the `extractors` list in `ExtractionTask`.
- `App`: the SwiftUI app, queue, settings, folder permissions, the browser window, and the About and Help windows. The browser's list is AppKit, because SwiftUI can't drag out several files that don't exist yet.
- `Resources`: the installer's text, and the logo, made by `Scripts/make-icon.swift` and `Scripts/make-logo.swift`.
- `Vendor`: pinned versions, licenses, two patches, and `7zip-bridge`, the C interface to 7-Zip.

### The patches

`Vendor/patches/libarchive-rar5-stored-checksum.patch` fixes a bug in libarchive 3.8.12: it doesn't check the checksum of uncompressed files in RAR5 archives, so damage goes unnoticed. Remove the patch once a release includes a fix. `FormatTests.testDamaged` will fail if it's still needed.

`Vendor/patches/7zip-no-temp-files.patch` makes 7-Zip keep intermediate data in memory. Otherwise it can write unencrypted data to a temporary file while creating an archive with a password.

### 7-Zip and the LGPL

Only 7-Zip's 7z and RAR readers and its 7z writer are built. By default they are linked into the app, which is fine for your own use.

7-Zip is under the GNU LGPL, which has conditions when you give the app to others. This is how Walnut meets them. It's a summary, not legal advice:

- Anyone can change 7-Zip and rebuild the app: all of Walnut's source, the build scripts, the patch and `Vendor/7zip-bridge` are in this repository.
- Every release includes the source of the 7-Zip version it uses.
- The license texts are in the app, and its About window says that it uses 7-Zip.

With a Developer ID you can also make 7-Zip a separate framework, using `Scripts/build-7zip.sh --shared`. An ad hoc signed app can't load one.

Its RAR code is based on unRAR and may not be used to develop a RAR (WinRAR) compatible archiver.

To update a library, change its version, URL and checksum in `Vendor/versions.env`, then run the build script and the tests.

## Releasing a new version

1. Set the version. This also raises the build number:

   ```bash
   Scripts/set-version.sh 1.0.1
   ```

2. Add what's new to `CHANGELOG.md`, and run the tests.
3. Make the installer. This checks the app and prints the installer's SHA-256:

   ```bash
   Scripts/release.sh
   ```

4. Commit, then tag it and publish the files in `build/release`:

   ```bash
   git tag v1.0.1 && git push origin main v1.0.1
   gh release create v1.0.1 build/release/* --title "Walnut 1.0.1" --notes "What's new"
   ```

5. Put the new `version` and `sha256` in `Casks/walnut.rb` in [homebrew-tap](https://github.com/tayyab-ash/homebrew-tap).
6. Update `src/release.ts` on the website.

Never replace a published installer. Homebrew checks its SHA-256, so make a new version instead.

## Testing

Engine tests, outside the sandbox:

```bash
swift test --package-path Packages/WalnutCore --parallel
```

Set `WALNUT_TEST_DIR` to a folder on another disk to run them there. On exFAT, tests that check Unix permissions or use a pipe fail, because exFAT has neither. Use a disk of at least 1 GB.

App, sandbox and interface tests, inside the real sandboxed app:

```bash
xcodebuild -project Walnut.xcodeproj -scheme Walnut -destination 'platform=macOS' test
```

`Scripts/make-fixtures.py` recreates the test archives (run `Scripts/build-libarchive.sh` first). It makes everything except the samples named `la-…`, which come from libarchive's own test suite. The encrypted 7z files named `enc-…` are only remade if `SEVENZZ` points to 7-Zip's command-line tool.

`MutationTests` feeds scrambled archives to both decoders. Set `WALNUT_MUTATIONS=2000` for a longer run after updating a library.

The large-archive test is skipped unless there is a file named `walnut-big.zip` or `walnut-big.7z` (password `walnut`) in `~/Library/Containers/com.tayyabx.walnut/Data/tmp`.

## License

Walnut's own code is under the [MIT License](LICENSE). These parts are not:

- `Vendor/7zip-bridge` is under the GNU LGPL 2.1 or later, like 7-Zip itself.
- `Vendor/patches` follow the license of the library they change.
- The test samples named `la-…` come from libarchive and are under its license.

## Third-party software

| Component | Version | License | How it's used |
|---|---|---|---|
| [libarchive](https://libarchive.org) | 3.8.12, with one patch | BSD 2-clause, some files under other permissive terms | Built into the app |
| [liblzma, from XZ Utils](https://tukaani.org/xz/) | 5.8.5 | BSD Zero Clause | Built into the app, for 7z and ZIP |
| [7-Zip](https://www.7-zip.org) | 26.07 with one patch, 7z and RAR only | GNU LGPL 2.1 or later, with the unRAR restriction for RAR code | Built into the app, or a separate framework |
| [Nunito](https://github.com/googlefonts/nunito) | 800 | SIL Open Font License | For the letters of the logo. The font isn't in the app |
| zlib, bzip2, libiconv, CommonCrypto | Part of macOS | | Used from the system |

Full license texts are in `Vendor/licenses` and inside the app, in `Contents/Resources/licenses`. The RAR and 7z test samples are covered by libarchive's license and aren't part of the app.
