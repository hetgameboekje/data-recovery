# Web + Linux/Pi version: detailed plan

Status: plan, fully worked out 2026-11-30 (sections 4b and 13 to 18 added); nothing built yet. Decided 2026-11-30. Summary lives in [PLAN.md](../PLAN.md) section 10; this file is the working document.
Branch: `web-linux`. Build and tests run on Windows (`dotnet build`, `dotnet test`); the Pi is tested by hand.

## 0. Decisions (from the conversation)

| # | Decision |
|---|---|
| 1 | Stay on C# / .NET 10. **No Java port**: .NET runs on Linux ARM64 and the BLL is already platform-neutral. |
| 2 | New frontend `RecoveryWeb` (ASP.NET Core, Razor Pages, Bootstrap 5, a little JavaScript, SignalR for progress). UI language: English. |
| 3 | The WinForms app (`RecoveryUI`) is frozen and retired once the web UI has the same features. The CLI stays (thin). |
| 4 | Windows: server listens on `127.0.0.1`. Pi: listens on the LAN, reachable as `discpi.local` (Pi 4, USB 3.0 is the only option). |
| 5 | Disks are **detected at runtime** (nothing hard-coded). Partitions are supported: every partition is its own source. |
| 6 | File systems: NTFS, exFAT, FAT32, ext4, btrfs, xfs. **Out of scope:** LVM, BitLocker. |
| 7 | Login: one user, simple. |
| 8 | One catalog file per source disk (the Pi has little storage). |
| 9 | Commits only under Timo's own git identity, never with Claude as author. |

## 1. Where the Windows ties are today

Findings from reading the code (2026-11-30):

- `RecoveryDAL` targets `net10.0-windows`; so do `RecoveryCli` and `RecoveryUI`. `RecoveryBLL` targets `net10.0` and has no Windows API calls.
- Windows-specific DAL files: `Storage/WindowsVolumeProvider.cs`, `WindowsPhysicalDeviceProvider.cs`, `WindowsProtectedLocations.cs`, `WslGateway.cs`, `KeepAwake.cs`, and the elevation check in `ServiceRegistration.cs` (`WindowsElevationInfo`).
- Files that mention Windows and must be checked for hidden assumptions (drive letters, `\`, `C:\`, "WSL"):
  `Configuration/EnvFile.cs`, `Configuration/EnvSettingsLoader.cs` (default `%LOCALAPPDATA%\RecoveryToolkit\logs`), `Storage/FileSystemAccess.cs`;
  BLL: `Models/Consolidation.cs`, `Models/Disk.cs`, `Models/PhysicalDevice.cs`, `Interfaces/IDataSources.cs`,
  `Services/ConsolidationService.cs`, `DiskService.cs`, `LinuxDiskService.cs`, `RunStateService.cs`, `ScanService.cs`, `Validation/PathSafetyValidator.cs`.
- `PhysicalDevice` is keyed by a Windows disk number (`int Number`) and `BusType` mirrors Windows `STORAGE_BUS_TYPE`. Linux needs a string id (`sda`, `nvme0n1`).
- `IWslGateway` and `LinuxDiskService` are about mounting ext4/btrfs/xfs through WSL. On Linux these file systems are mounted natively, so the idea needs to be generalised.
- Services currently get **one** catalog through `ICatalogStore` (singleton). One catalog per disk needs a per-job catalog.
- Deletion confirmation (`IDeletionConfirmer.ConfirmFinal`) is synchronous. A web version has to wait for a click.

## 2. Target layout

```
src/
  RecoveryBLL/            net10.0           unchanged except the model/interface changes in section 4
  RecoveryDAL/            net10.0           SQLite, SQL Server, XML, .env, FileSystemWalker, FileStore, file readers
  RecoveryDAL.Windows/    net10.0-windows   volumes, physical devices, protected locations, WSL, keep-awake, elevation
  RecoveryDAL.Linux/      net10.0           lsblk, /proc/mounts, mounting, protected locations, smartctl
  RecoveryWeb/            net10.0           ASP.NET Core (Razor Pages)
  RecoveryCli/            net10.0           thin console frontend (uses the same DAL selection)
  RecoveryUI/             net10.0-windows   frozen
tests/
  RecoveryBLL.Tests/      existing
  RecoveryDAL.Linux.Tests/ new: parsers on sample lsblk / mounts text (runs on Windows too)
  RecoveryWeb.Tests/      new: auth, job runner, deletion confirmer
```

Rules stay the same: `Web/CLI → BLL ← DAL.*`. The BLL never references SQLite, SQL Server, ASP.NET or an OS API.

Selecting the OS layer happens in one place, `AddRecoveryPlatform(services, settings)`:
`OperatingSystem.IsWindows()` → `RecoveryDAL.Windows`, `OperatingSystem.IsLinux()` → `RecoveryDAL.Linux`, anything else → clear error.
The Windows project is only referenced on Windows builds (`Condition="$([MSBuild]::IsOSPlatform('Windows'))"`), or always, because it is only loaded when needed. Decide when building step 1.

## 3. Interface map (what each OS implements)

| BLL interface | Windows (exists) | Linux (new) |
|---|---|---|
| `IVolumeProvider` | `WindowsVolumeProvider` | `LinuxVolumeProvider`: a mounted partition from `lsblk` + `/proc/mounts`. `Serial` = file system UUID, `Root` = mount point |
| `IPhysicalDeviceProvider` | `WindowsPhysicalDeviceProvider` (IOCTL) | `LinuxPhysicalDeviceProvider`: `lsblk` fields `TRAN` (bus), `ROTA` (HDD/SSD), `RM`, `MODEL`, `SERIAL`, `SIZE`, `DISC-GRAN` (TRIM) |
| `IProtectedLocations` | `WindowsProtectedLocations` | `LinuxProtectedLocations`: `/`, `/boot`, `/etc`, `/proc`, `/sys`, `/dev`, `/run`, `/var/lib/recovery-toolkit`, the app folder; `Normalize` = `realpath` |
| `IWslGateway` / mounting | `WslGateway` | new generic **`IPartitionMounter`**: `MountReadOnly(device, fsType)` → mount point, `Unmount`, `GetMountIdentity`; Linux implementation calls the helper script (section 5.4) |
| `IKeepAwake` | `KeepAwake` | `systemd-inhibit` if present, otherwise no-op (the Pi does not sleep) |
| `IElevationInfo` | `WindowsElevationInfo` | `geteuid() == 0` (normally false; mounting goes through the helper) |
| `IProcessInfo` | `ProcessInfo` | check that it is portable (`Process.GetProcessById` + start time); fix if not |
| `IRunStateStore` / `ICleanupLogStore` | files in the log dir | same classes, new default directory (section 5.7) |
| `IFileSystemWalker`, `IFileStore`, `IFileContentReader`, `ISourceFileOperations` | shared | shared; check long-path and case-sensitivity assumptions |

`IWslGateway` stays for Windows; `LinuxDiskService` keeps working there. On Linux the same screens ("catalog this partition") use `IPartitionMounter`.

## 4. Model and interface changes (BLL)

1. `PhysicalDevice`: add `string DeviceId` (`PhysicalDrive3` on Windows, `sda` on Linux). `Number` stays for Windows and is `-1` elsewhere, or becomes nullable. Update every use.
2. `BusType`: keep the enum; Linux maps `TRAN` values (`usb`, `sata`, `ata`, `nvme`, `sas`, `mmc`) to it. `mmcblk` (SD card) → `Sd`.
3. New `PartitionInfo` record: `DevicePath`, `ParentDeviceId`, `PartitionNumber`, `FileSystem`, `Label`, `Uuid`, `SizeBytes`, `MountPoint?`, `IsReadOnly`, `Supported`, `Reason?`.
4. New `IPartitionProvider.GetPartitions()` (Linux); on Windows it returns the mounted volumes plus what WSL can see.
5. **Volume identity must match across OSes**, so the same physical disk is recognised when its catalog is merged. Compare `WindowsVolumeProvider` serial format with Linux UUIDs: NTFS serial = 16 hex digits on both; FAT/exFAT is `XXXXXXXX` on Windows and `XXXX-XXXX` on Linux. Add `VolumeSerial.Normalize()` (upper case, no dashes) and use it on both sides. Verify against a real disk before relying on it.
6. `PathSafetyValidator`: remove drive-letter logic from shared code; ask `IProtectedLocations` instead. Add tests with Linux-style paths.
7. `IDeletionConfirmer` stays synchronous; the web implementation blocks the job thread on a `TaskCompletionSource` until the person answers (section 6.4). No answer within the time-out means "no".
8. `ServiceRegistration` (DAL): split into neutral part and platform part. Catalog access becomes per job (section 7).

## 4b. Paths and names across Windows and Linux (found in the code, 2026-11-30)

This is the biggest hidden Windows tie, and the first version of this plan missed it. The catalog stores **paths relative to the volume root, with `\` as separator, in a `COLLATE NOCASE` column** (`UNIQUE(disk_id, path)`; 60 MB for 141,525 files, about 425 bytes per file). The BLL builds and compares paths with `"\\"` in about 60 places (`ScanService`, `ConsolidationService`, `ConsolidationPlanner`, `CleanupService`, `RunStateService`, `PathSafetyValidator`) and uses `Path.GetFullPath`, `Directory.*` and `File.*` directly in 11 files.

### Decision: the catalog format stays exactly as it is
- Catalog path = relative to the volume root, `\` separators, case-insensitive. Existing catalogs, `merge`, the report and the copy plan keep working, and a catalog made on the Pi merges with one made on the PC.
- A Linux walker converts `/` to `\` on the way in. Reading a file converts back. So **one conversion layer sits at the DAL edge**, and the BLL keeps its `\` logic.

### New BLL interface `IPathRules` (implemented per OS in the DAL)
| Member | Windows | Linux |
|---|---|---|
| `string NativeSeparator` | `\` | `/` |
| `string ToNative(string volumeRoot, string catalogPath)` | `root + path` | `root + path.Replace('\\','/')`, then decode the backslash escape (below) |
| `string ToCatalog(string volumeRoot, string nativeFullPath)` | strip root | strip root, `/` to `\`, encode the escape |
| `StringComparison PathComparison` | OrdinalIgnoreCase | **OrdinalIgnoreCase for catalog paths** (they are catalog paths); native comparisons use `Ordinal` |
| `bool IsRooted(string)` / `string RootOf(string)` | `C:\`, `\\?\` | `/`, `/mnt/recovery/<id>` |

Steps in the BLL: services take `IPathRules` through the constructor; every `root.EndsWith('\\') ? root : root + "\\"` and every `File.*`/`Directory.*` call on a catalog path goes through it. This is a mechanical change of about 60 lines, with the existing 68 tests as the safety net, done **before** any Linux code (M1 step 3).

### Names that Linux allows and the catalog cannot hold
| Case | What happens today (Windows) | Decision for Linux sources |
|---|---|---|
| A name contains `\` (legal on ext4) | cannot occur | Encoded as `⧵` (U+29F5) in the catalog and decoded again by `ToNative`. A name that already contains `⧵` is reported as an error and skipped (practically never). |
| Two names that differ only in case in one folder (`A.jpg`, `a.jpg`) | cannot occur | The catalog is case-insensitive, so the second file would break `UNIQUE(disk_id, path)`. **v1:** the second file is *not* catalogued, counted as "name clash (upper/lower case)", and listed in the report with a warning that it is not copied. **Later:** a reversible suffix (`~case2`) stored with a side table. Shown as a risk, not hidden. |
| Name is not valid UTF-8 (old Latin-1 names) | cannot occur | .NET replaces the bad bytes by U+FFFD, and the file can no longer be opened by that name. The walker checks that the name round-trips; if not, the file is listed as "unreadable name" (error text in the catalog) and counted. Never silently skipped. |
| Folder names `lost+found`, `.Trash-1000`, `.Trash-1001`, `$RECYCLE.BIN`, `System Volume Information` | n/a | Added to the skip list in `dictionaries.xml`. `.Trash-*` needs a prefix rule: add `skipFolderPrefix` entries next to `skipFolder`. |
| Sockets, FIFOs, device nodes | n/a | Walker yields **regular files only**. Symlinks are never followed (already so). Hard links count as separate files, same as on NTFS. |
| Permissions on ext4/xfs/btrfs (files owned by another uid, mode 0600) | n/a | See section 5.4: the service gets `CAP_DAC_READ_SEARCH` (read-only bypass). NTFS/exFAT/FAT mounts use `uid`/`gid`/`umask=0222`. |

### Names that Windows destinations cannot hold (copy plan, Linux source to NTFS/exFAT/FAT32)
- Characters `< > : " | ? *`, trailing space or dot, reserved names (`CON`, `NUL`, `COM1` …), names over 255 UTF-16 characters, full paths over 260 characters (Windows already warns for those).
- New pure BLL class `DestinationNameRules` (like `FileTagger`: static, tested): input name + destination file system, output a legal name. Illegal characters become `_`; a clash with an existing name gets ` (2)` (the existing never-overwrite rule). The plan shows each renamed file in its own "renamed" list, so nothing changes name unseen.
- Reverse direction (NTFS source to ext4 destination) needs no change; ext4 allows everything except `/` and NUL, and has a 255-**byte** name limit (long Chinese or emoji names need checking: `DestinationNameRules` counts UTF-8 bytes for ext4/xfs/btrfs).
- Modified times: FAT/exFAT round them (existing handling, risk table item 9); ext4 stores nanoseconds, which the catalog keeps as ticks. No change needed.

### Volume identity across OSes (follow-up to section 4 item 5)
`VolumeSerial.Normalize()` = upper case, remove `-`. NTFS: Windows `GetVolumeInformation` gives a 32-bit serial, while Linux `blkid` gives the full 64-bit NTFS serial (boot sector offset 0x48). The 32-bit value is derived from the 64-bit one, but **which half, and whether the two OSes agree, must be checked on a real disk** (M0). If they do not match, identity becomes (64-bit serial from the boot sector, size) on both OSes, and existing Windows catalogs get a one-time alias row `disk_alias(serial_old, serial_new)` the first time a disk is seen with both values. exFAT/FAT: both OSes give the same 32-bit serial (Linux prints `XXXX-XXXX`). ext4/xfs/btrfs: UUID (Windows via WSL already uses it). **Verify on a real NTFS disk read on both OSes before merging any Pi catalog into the PC catalog** (this becomes a manual test in section 11 and a step in M0).

## 5. Linux layer in detail

### 5.1 Detecting disks
- Command: `lsblk --json --bytes --paths --output NAME,KNAME,TYPE,PKNAME,SIZE,MODEL,SERIAL,VENDOR,TRAN,ROTA,RM,HOTPLUG,RO,FSTYPE,LABEL,UUID,PARTN,MOUNTPOINTS,DISC-GRAN`.
- Parse in a pure class (`LsblkParser`) that takes the JSON text, so it is tested with sample files in `tests/RecoveryDAL.Linux.Tests/Samples/`.
- Tree: `disk` → `part` (→ optional `crypt`/`lvm`, which are shown as "not supported"). Loop and ram devices are ignored.
- The disk that holds `/` (the Pi's own SD card / boot disk) is marked **system** and can never be a source or destination.
- Refresh on demand (button) and every few seconds on the Disks page. No udev dependency needed for the first version.

### 5.2 Supported file systems and mount options
All mounts are read-only and never touch the journal.

| FS | Mount | Notes |
|---|---|---|
| ntfs | `ntfs-3g -o ro,nosuid,nodev,noexec` (or `-t ntfs3 -o ro`) | dirty/hibernated volume: mount read-only anyway, show a warning |
| exfat | `-t exfat -o ro,nosuid,nodev,noexec` | kernel driver (Pi OS bookworm) |
| vfat | `-t vfat -o ro,nosuid,nodev,noexec` | |
| ext4 | `-t ext4 -o ro,noload,nosuid,nodev,noexec` | `noload` = no journal replay, so nothing is written |
| xfs | `-t xfs -o ro,norecovery,nosuid,nodev,noexec` | |
| btrfs | `-t btrfs -o ro,nosuid,nodev,noexec` | |
| other | not mounted | shown as unsupported with the reason |

Packages on the Pi: `ntfs-3g`, `exfatprogs` (or kernel exfat), `btrfs-progs`, `xfsprogs`, `smartmontools`, `util-linux` (default).

### 5.3 Mount points and identity
- Mount under `/mnt/recovery/<uuid>`. Identity of the catalogued volume = file system UUID + size (the same idea as volume serial + size on Windows).
- If a partition is already mounted by the OS (desktop automount), reuse that mount only when it is read-only; otherwise refuse and tell the person to unmount it.

### 5.4 Privileges: helper script + sudoers
The web server runs as its own user `recovery` (not root). One small script does the privileged part:

```
/usr/local/sbin/rt-mount     (root:root, mode 0755)
  rt-mount mount   <device> <fstype>   -> mounts read-only on /mnt/recovery/<uuid>, prints the mount point
  rt-mount umount  <mountpoint>
```
Checks inside the script, before anything runs:
- `<device>` must match `^/dev/(sd[a-z]+[0-9]+|nvme[0-9]+n[0-9]+p[0-9]+|mmcblk[0-9]+p[0-9]+)$` and be a partition, not the system disk.
- `<fstype>` must be one of the table above; the mount options are fixed in the script, never passed in.
- `<mountpoint>` must be directly under `/mnt/recovery/`.
- No shell expansion of arguments.

```
# /etc/sudoers.d/recovery
recovery ALL=(root) NOPASSWD: /usr/local/sbin/rt-mount
```
The script and the sudoers file are installed by `install.sh` (section 8) and live in the repo under `deploy/linux/`.

**Reading files owned by other users.** ext4/xfs/btrfs keep their on-disk permissions, so the `recovery` user cannot read a root-owned 0600 file on a read-only mount. The unit gets `AmbientCapabilities=CAP_DAC_READ_SEARCH` (bypasses read and search checks only; it cannot write, and the mount is read-only anyway). `CapabilityBoundingSet=` must still contain what `sudo` and `mount` need (`CAP_SETUID CAP_SETGID CAP_AUDIT_WRITE CAP_SYS_ADMIN CAP_DAC_READ_SEARCH`). **Unverified, so M0 spike 3 tests it.** Fallback if `sudo` fails under the bounding set: replace sudo by a small root-owned `rt-mount.service` listening on a Unix socket (`/run/rt-mount.sock`, mode 0660, group `recovery`) that accepts only the two validated commands. NTFS, exFAT and FAT mounts instead use `uid=recovery,gid=recovery,umask=0222`.

### 5.5 Mount journal and crash safety
Reuse `RunStateService`/`IRunStateStore`: a lease for every mount. At each start, leases whose process is gone are freed and their mounts unmounted through the helper (same idea as the WSL journal). On shutdown the service unmounts everything it mounted.

### 5.6 Safety rules that carry over
- Catalog, logs and journal never live on a source disk. Linux check: compare the device of the catalog directory (`stat` device id → `lsblk`) with the partition being scanned; refuse on a match. The Pi's own SD card is the normal home for catalogs.
- A copy destination keeps a minimum of free space on the system disk (same rule as `SystemDriveMinFree`, applied to `/`).
- Unplugging a disk: copy waits up to 30 minutes (existing behaviour); scans stop and leave the files untouched. A vanished device node means the mount is dead: unmount with `-l` through the helper and mark the run "waiting".
- Never delete, never overwrite (`name (2)`), delete only after the two confirmations. Unchanged.

### 5.7 Default folders on Linux
| What | Default | Setting |
|---|---|---|
| Catalogs | `/var/lib/recovery-toolkit/catalogs/` | `CATALOG_DIR` |
| Logs, journal, cleanup log | `/var/lib/recovery-toolkit/logs/` | `LOG_DIR` |
| Config (dictionaries, auth) | `/etc/recovery-toolkit/` | `DICTIONARIES_FILE`, `AUTH_FILE` |
| Mount points | `/mnt/recovery/` | fixed |

Windows keeps its current defaults.

### 5.8 SMART (later, Phase 5b)
`smartctl -j -d sat /dev/sdX` through USB bridges (JSON output), NVMe through its own log. Not part of the first milestones.

## 6. Web layer in detail

### 6.1 Structure
```
RecoveryWeb/
  Program.cs                 host, auth, DI, SignalR, background services
  Pages/                     Razor Pages: Login, Setup, Index, Disks, Scan, Report, Copy, DiskMap, Junk, Cleanup, Catalogs, Settings
  Hubs/JobHub.cs             SignalR: progress + log lines
  Jobs/JobRunner.cs          BackgroundService, one queue, one job per disk at a time
  Jobs/JobState.cs           persisted state (resume), shown on every page
  Services/WebDeletionConfirmer.cs
  Auth/                      cookie login, PBKDF2 hasher, lockout
  wwwroot/                   bootstrap, site.css, site.js
```
Pages are thin: they call BLL services and show view models, like the WinForms controllers do. No logic in `.cshtml`.

### 6.2 Pages (order of building)
1. Setup/Login · 2. Home (totals, next step, running job) · 3. Disks (detected disks and partitions, tick, Scan) · 4. Scan (live progress) · 5. Report · 6. Copy (add backup disks, **Check the plan**, **Start copying**) · 7. Disk map · 8. Junk and apps · 9. Cleanup · 10. Catalogs (list, download `.db`, merge) · 11. Settings (paths, thread count, expert mode).
Simple and Expert mode carry over (Expert = more columns, options and the live log).

### 6.3 Jobs
- A job is a scan, hash, plan, copy, verify, cleanup, or merge. It is started by a POST and returns at once with a job id.
- `JobRunner` (a `BackgroundService`) runs jobs, keeps going when the browser is closed, and writes progress to `JobState` (SQLite file `jobs.db` next to the logs, or the existing run-state file).
- Progress goes to the page through SignalR (`JobHub`); a reconnecting page asks for the current state first, so a refresh never loses it.
- Cancel = `CancellationToken`; resume after a restart reuses the existing resume logic (journal, `.rtpart`).
- Only one job per source disk; a copy locks its destinations.

### 6.4 Deletion confirmation
Delete is two steps, as in the desktop app: (1) the person approves the exact list by its code; (2) a second confirmation right before deleting. `WebDeletionConfirmer.ConfirmFinal` publishes a "confirm now" request to the page and waits (max 10 minutes) for the answer from a separate POST with an anti-forgery token. Time-out or "no" = nothing is deleted.

### 6.5 Disk map (CSS blocks)
`DiskMapService`/`TreemapLayout` already produce proportional rectangles. The page renders them as absolutely positioned `div`s with percent coordinates; colours come from `config/dictionaries.xml` as CSS classes; hover shows name and size; double-click zooms into a folder (new request with the prefix); extra copies get a striped background, "not fingerprinted yet" a dotted border. Very small blocks are merged by the existing layout code. "Show in Explorer" becomes "copy path". "Save as PNG" is dropped at first.

### 6.6 Login
- One user. First start has no password: `/Setup` asks for one (min. 12 characters) and stores `{salt, hash, iterations}` in `AUTH_FILE` using `Rfc2898DeriveBytes.Pbkdf2` (SHA-256, 600 000 iterations). No Identity framework.
- Cookie authentication, `HttpOnly`, `SameSite=Strict`, sliding 8 hours; every page needs it except Login/Setup.
- Failed attempts: in-memory counter per client with growing delay (1, 2, 4 … up to 60 s).
- Anti-forgery tokens on every POST (Razor Pages default).
- On Windows with the server on `127.0.0.1`, login stays on (a second user on the same PC could otherwise delete files).
- Plain HTTP on a LAN can be read by others on that network. Optional later: HTTPS with a self-signed certificate (`Kestrel` certificate setting) or a reverse proxy.
- "Change password" page; a reset is done by deleting `AUTH_FILE` on the machine.

### 6.7 Settings
New keys next to the existing `.env` ones: `WEB_URLS` (default `http://127.0.0.1:5000` on Windows, `http://0.0.0.0:5000` on Linux), `CATALOG_DIR`, `AUTH_FILE`. Environment variables override the file, as today.

## 7. Catalogs: one file per disk

Interpretation to confirm: every catalogued source disk gets its own SQLite file `<disk-id>.db` in `CATALOG_DIR`, so each file stays small and can be copied off the Pi.

Consequences and work:
- **Per-job catalog.** `SqliteDb` is a singleton today. Introduce `ICatalogContextFactory.Open(diskId)`; a job creates a scope with its own repositories. `ICatalogSourceFactory` (already used for merge) is the model.
- **Cross-disk results need one catalog.** "Unique vs duplicate" and the copy plan compare files across disks, so the **Report** and **Copy** pages work on a combined catalog. Options, cheapest first:
  1. Download the per-disk files and run `rtcatalog merge` on the PC (exists).
  2. A "Combine catalogs" button on the Catalogs page that merges selected files into `combined.db` on the Pi when there is room (uses `MergeService`).
  Report and Copy on the Pi therefore ask which catalogs to use (default: combined).
- Per-disk reports (size, file types, junk, disk map) work on a single file without merging.
- Existing `catalog.db` files keep working: they are just another catalog in the list.
- The disk id is the volume identity (section 5.3), so re-scanning a disk reuses its file.

## 8. Deployment on the Pi

- Raspberry Pi 4, 64-bit Raspberry Pi OS Lite, `linux-arm64`. Powered USB hub for bus-powered disks. `avahi-daemon` (default) gives `discpi.local`.
- `dotnet publish src/RecoveryWeb -c Release -r linux-arm64 --self-contained -p:PublishSingleFile=true -o publish/linux-arm64`.
- `deploy/linux/` in the repo:
  - `install.sh`: creates user `recovery`, folders (section 5.7), installs the helper and sudoers file, copies the publish output to `/opt/recovery-toolkit/`, installs and starts the unit.
  - `recovery-toolkit.service` (`User=recovery`, `Restart=on-failure`, `NoNewPrivileges` is **not** set because `sudo` is needed for the helper, `ProtectSystem=full`, `ReadWritePaths=/var/lib/recovery-toolkit`).
  - `rt-mount`, `recovery.sudoers`.
  - `README.md`: first start, find the password setup page, updating, uninstall.
- Windows: `dotnet publish src/RecoveryWeb -c Release -r win-x64 …`; optional tray/launcher later.

## 9. Tests

| Area | Tests |
|---|---|
| `LsblkParser` | USB HDD with 2 partitions (NTFS + ext4), SD card boot disk, NVMe, empty USB reader, unknown FS, LVM/crypt marked unsupported, odd characters in labels |
| `LinuxProtectedLocations` | `/` refused as a whole, `/home/x` allowed, `/mnt/recovery/<id>` allowed, symlink resolves into `/etc` refused |
| `PathSafetyValidator` | Linux-style paths, case-sensitive names, no drive-letter assumptions |
| `VolumeSerial.Normalize` | NTFS 16 hex, FAT `XXXX-XXXX` vs `XXXXXXXX` |
| Mount helper | argument validation with a fake runner (bad device, bad FS, bad mount point, system disk) |
| Auth | setup once only, wrong password delays, cookie required, CSRF required |
| `WebDeletionConfirmer` | answer yes, answer no, time-out = no |
| Job runner | cancel, resume, one job per disk, progress events in order |
| Existing 68 tests | stay green on Windows after every step |
| On the Pi (manual) | list in section 11 |

## 10. Milestones

Each milestone ends with: `dotnet build` and `dotnet test` green on Windows, one commit (or a few), README/PLAN updated.

**M0: facts from the Pi** (section 14): `collect-samples.sh`, five spikes, samples committed. No production code.

**M1: DAL split and Linux providers**
1. Add `.gitattributes` (`* text=auto`, `*.sh text eol=lf`, `*.sln* text eol=crlf`) so line endings stop showing as changes. Do this first, in its own commit.
2. GitHub Actions build on Windows and Ubuntu (section 17), so every later step gets a Linux result.
3. `IPathRules` through the BLL (section 4b); the 68 tests stay green. `DestinationNameRules` with tests.
3b. Create `RecoveryDAL.Windows`; move the Windows files; keep names and namespaces working.
3c. `RecoveryDAL` → `net10.0`; fix what no longer compiles. `RecoveryBLL.Tests` → `net10.0` with OS traits.
4. Section 4 model changes; `PathSafetyValidator` without drive letters; volume identity rule from M0.
5. `RecoveryDAL.Linux`: `LsblkParser`, providers, `LinuxProtectedLocations`, `IPartitionMounter`, helper script, default folders.
6. `AddRecoveryPlatform`; make `RecoveryCli` `net10.0` and run on both OSes.
7. Tests from section 9 (parsers, protected locations, validator).
   Done when: the CLI builds for `win-x64` and `linux-arm64`, tests are green, and `rtcatalog disks` on the Pi lists the real disks and partitions.

**M2: Web foundation**
`RecoveryWeb` project, Setup/Login, layout (Bootstrap, local files), Home, Disks, `JobRunner` + `jobs.db` + SignalR (section 15), Scan page, per-disk catalogs (15.4), security headers (15.5). Done when: on the Pi, log in, tick a partition, press Start, see live progress, and find `<disk-id>.db` in `CATALOG_DIR`.

**M3: Report, Copy, Catalogs**
Report (per disk and combined), Copy (plan, start, resume), Catalogs page (download, combine). `WebDeletionConfirmer`. Done when the three-step flow from the README works in the browser.

**M4: Disk map, Junk, Cleanup, Settings** (CSS blocks, two-step delete, undo).

**M5: Deployment**
Section 16 (update, uninstall, shutdown, healthz), `deploy/linux/`, publish scripts, README section "Run on a Raspberry Pi", retire `RecoveryUI` (remove from the solution once feature parity is confirmed).

**M6 (later)** Roadmap phases 4, 5b, 5 (corrupt files, surface scan with `smartctl`, PhotoRec/undelete/imaging), written platform-neutral.

## 11. Manual checklist on the Pi (before calling M2/M3 done)
- [ ] `lsblk` view in the UI matches reality: USB HDD with two partitions, USB stick, SD card boot disk (marked system, not selectable).
- [ ] NTFS, exFAT, FAT32, ext4 partitions each mount read-only and scan; `touch` on them fails.
- [ ] A dirty NTFS volume mounts read-only with a warning, and nothing is written (compare a hash of the first and last MB before/after).
- [ ] Catalog on the source disk is refused.
- [ ] Pull the USB cable during a scan and during a copy; the run waits or stops cleanly, the mount is cleaned up on the next start.
- [ ] `kill -9` the service during a mount; after restart the mount is freed.
- [ ] Wrong password delays; no page works without login; the browser can be closed during a scan and the scan continues.
- [ ] A catalog made on the Pi merges into the PC catalog and recognises the same disk (identity check, section 4.5).
- [ ] Linux names: a file `a`, two files `A.jpg`/`a.jpg`, and a Latin-1 name on an ext4 disk are reported (not silently dropped); a copy to NTFS renames `a:b.txt` and lists it.
- [ ] Same NTFS disk scanned on Windows and on the Pi gives the same disk identity (section 4b).
- [ ] ext4 files owned by another uid are readable (section 5.4) and the disk is still untouched afterwards.
- [ ] Throughput: hash speed on the Pi 4 for HDD and for SSD, noted in PLAN.md.

## 12. Risks
| Risk | Mitigation |
|---|---|
| I cannot run the Pi | CI on Ubuntu (17), samples from `collect-samples.sh` (14), Timo runs the manual checklist |
| Volume identity differs between Windows and Linux | `VolumeSerial.Normalize` + real-disk check (section 4.5) before merging catalogs from both |
| Mount helper is a root-level entry point | Fixed options, strict argument checks, tests, narrow sudoers rule |
| Pi under-voltage with bus-powered disks | Powered USB hub; mention in the README |
| Web UI exposes delete operations on the LAN | Login, CSRF, two-step delete, listen on LAN only on the Pi |
| Per-disk catalogs hide cross-disk duplicates | Combined catalog for Report/Copy (section 7) |
| Windows-only assumptions hidden in the BLL | File list in section 1, `IPathRules` (4b), tests with Linux-style paths |
| Case-clash and non-UTF-8 names cannot be catalogued | Reported and counted, never silent (4b); suffix scheme later |
| NTFS serial differs between OSes | M0 spike, alias table (4b) |
| `sudo` helper vs capability bounding set | M0 spike 3; fallback: root helper behind a Unix socket |
| No hardware SHA-256 on the Pi 4 | Measured in M0; xxHash128 is the fingerprint, SHA-256 only for verify |

## 13. Decisions on the open questions (2026-11-30)

The earlier questions are answered here so the work can start. Each can be reversed before the milestone that uses it.

| # | Question | Decision | Why |
|---|---|---|---|
| 1 | Per-disk catalogs, as in section 7? | **Yes.** One `<disk-id>.db` per catalogued volume; a folder scan on that volume goes into the same file. Cross-disk views use a combined catalog. | Matches "one catalog file per disk"; each file can be copied off the Pi. |
| 2 | Room for a combined catalog on the Pi? | **Allowed, never required.** Size is about 425 bytes per file (real data: 60 MB for 141,525 files), so 1 million files is about 430 MB and 5 million about 2 GB. "Combine" checks that free space is at least 2 times the sum of the selected files and refuses otherwise. `combined.db` is derived data and can always be rebuilt, so it may be deleted freely (with the normal two-step check). | The Pi's SD card is usually 32 GB or more; the PC remains the place for very large sets. |
| 3 | `RecoveryUI` at M5 | **Remove it from the solution at M5 and tag the last commit `winforms-final`.** The folder is deleted in the same commit, and the tag keeps it recoverable. | No dead code to maintain; nothing is lost. |
| 4 | HTTPS | **HTTP in M5; optional HTTPS in M6.** `install.sh --https` creates a self-signed certificate and sets Kestrel to use it. The README says plainly that HTTP on a LAN can be read by others on it. | A browser warning for self-signed certificates is a usability cost; the first release is for a home LAN. |
| 5 | Hostname | `discpi.local` (from decision 4 in section 0), set by `install.sh` through `hostnamectl`; `avahi-daemon` is already on Raspberry Pi OS. Windows machines older than 10 may need Bonjour; the IP address works as well. | |
| 6 | Where does the Pi keep catalogs if the SD card is small? | `CATALOG_DIR` may point to a **dedicated app disk** (never a source disk): the check in section 5.6 refuses a catalog on a disk being scanned, so one external SSD can hold catalogs and logs for all sources. | Also reduces SD-card wear. |

## 14. M0: collect facts on the Pi before building (no code risk)

The assistant cannot touch the Pi, so the first milestone is a data-gathering script. It replaces guessing and gives the parser tests real input.

`deploy/linux/collect-samples.sh` (read-only; writes one text file, no mounts, no writes to any disk):
- `uname -a`, `cat /etc/os-release`, `dotnet --info` (if installed), `free -m`, `df -h`, `cat /proc/cpuinfo | grep -i "model\|features"` (shows whether the CPU has `sha2`/`aes`).
- `lsblk --json --bytes --paths -o NAME,KNAME,TYPE,PKNAME,SIZE,MODEL,SERIAL,VENDOR,TRAN,ROTA,RM,HOTPLUG,RO,FSTYPE,LABEL,UUID,PARTN,MOUNTPOINTS,DISC-GRAN` and the same without `--json`.
- `cat /proc/mounts`, `blkid`, `lsusb -t`, `dmesg | grep -i "uas\|usb-storage\|under-voltage"`.
- `sudo -n true` result (is passwordless sudo set up), `getcap` and `systemd --version`.
- Per partition (only if it is **already mounted** by the OS): `findmnt -J`. Nothing is mounted by the script.

Spikes to run by hand with the output saved next to the samples (each is a yes/no with a number):
1. **NTFS serial**: for one NTFS disk, record the Windows serial (`fsutil fsinfo ntfsinfo X:` gives the 64-bit serial; `vol X:` the 32-bit) and the Linux one (`blkid`). Settles the identity rule in section 4b.
2. **Read permissions**: mount an ext4 disk read-only by hand, create nothing, and see whether the `recovery` user can read files owned by another uid; then test `AmbientCapabilities=CAP_DAC_READ_SEARCH` in a throwaway unit (section 5.4).
3. **sudo + capability bounding set**: confirm that `sudo /usr/local/sbin/rt-mount` still works from a unit with a restricted `CapabilityBoundingSet`. If it does not, use the fallback in section 5.4.
4. **Hash speed**: `openssl speed -evp sha256` and a timed `sha256sum` of a 1 GB file from the USB disk. Needed because the Raspberry Pi 4 CPU (Cortex-A72) has **no hardware SHA-256**; expect about 60 to 100 MB/s, which is slower than a USB 3.0 HDD can deliver (100 to 150 MB/s). That matters only for the SHA-256 verify step; the xxHash128 fingerprint is fast enough. The number goes into PLAN.md.
5. **UAS quirks**: some USB-SATA bridges misbehave with UAS under heavy read. Note the bridge's `idVendor:idProduct` and whether a long `dd if=/dev/sdX of=/dev/null bs=1M count=20000` finishes cleanly.

Done when the sample file is in `tests/RecoveryDAL.Linux.Tests/Samples/` and the five spike results are written in section 11.

## 15. Web layer: contracts

### 15.1 Page and endpoint map
All pages need login except `/Login` and `/Setup`. `POST` always carries the anti-forgery token. Handlers only call a service and return a redirect or JSON; no logic in the page.

| Page | GET shows | POST / handler |
|---|---|---|
| `/` Home | totals, one "Next step" sentence, running job, last error | none |
| `/Disks` | physical disks, partitions, file system, bus, free space; **System** disk greyed out and not selectable; unsupported partitions with the reason | `?handler=Refresh` |
| `/Scan` | the tick list from Disks, folder picker below a mounted partition, options (Expert) | `Start` returns `jobId`, then redirects to `/Jobs/{id}` |
| `/Jobs/{id}` | live progress, log (Expert), Cancel | `Cancel` |
| `/Report` | tiles, per type and per disk tables, the sentence ("One copy of everything needs 135.77 GB"), duplicate check | `VerifyDuplicates` starts a job |
| `/Copy` | step 1 destination (disk or folder), step 2 plan, step 3 start, same wording as the desktop app | `Plan`, `Start`, `Resume` |
| `/DiskMap` | CSS treemap, legend, expert: tree and extension list | `?prefix=` zooms |
| `/Junk`, `/Cleanup` | tabs as in the desktop app | `Plan`, `Approve`, `Confirm`, `Undo` |
| `/Catalogs` | per-disk files with size and last scan, download, combine, delete | `Combine` (job), `Delete` (two-step) |
| `/Settings`, `/Account` | paths, thread count, expert mode (stored as a cookie plus `settings.json`), change password | |

- **Folder picker** is server side and restricted: on Linux it lists only below `/mnt/recovery/<id>`; on Windows only drives and folders that pass `PathSafetyValidator`. The page never accepts a free path that has not passed `PathSafetyValidator` again on the server (the browser is not trusted).
- JSON endpoints for the live parts: `GET /api/jobs/current`, `GET /api/disks`. Nothing else is public API.

### 15.2 Jobs
`jobs.db` (SQLite, in `LOG_DIR`, never on a source disk):

```
jobs(id TEXT PK, kind TEXT, state TEXT, catalog TEXT, params_json TEXT, created, started, finished,
     progress_json TEXT, error TEXT, confirm_json TEXT)
state: queued | running | waiting-for-person | waiting-for-disk | cancelling | succeeded | failed | cancelled | interrupted
```
- On start of the service every job in `running` becomes `interrupted` and is **offered** for resume (never resumed on its own): the run-state journal frees mounts and `.rtpart` files first (existing logic), then the page shows "Continue" or "Forget".
- Concurrency: one job per physical disk, at most **2 running jobs in total** on Linux (CPU and USB bandwidth), 1 copy per destination (existing destination lease). Others wait in `queued`.
- A job is a thin wrapper: `IJob.Run(IProgress<ProgressInfo>, CancellationToken)` calls the existing BLL service. Progress is the existing `ProgressInfo`. The runner throttles to 4 updates per second per job.
- `waiting-for-person` (deletion step 2) and `waiting-for-disk` (copy waiting for an unplugged disk) are real states, shown on Home so the person sees that something needs them. The deletion request has a 10 minute time-out and then counts as "no".

### 15.3 SignalR (`/hubs/jobs`)
Server to client: `Progress(jobId, ProgressInfo)`, `Log(jobId, level, text)`, `StateChanged(jobId, state)`, `ConfirmRequested(jobId, DeletionBatch summary)`. Client to server: none (all actions are POSTs, so the hub cannot change anything). A reconnecting page first loads `GET /api/jobs/current`, then listens, so a refresh or sleeping phone loses nothing. Falls back to polling every 2 s if WebSockets are blocked.

### 15.4 Per-job catalog (section 7, how it is wired)
- BLL services are registered as `Transient` and depend on `ICatalogStore`, which is a singleton today. Change to: a scoped `ICatalogContext { string Path }` set when the job starts, and `ICatalogStore` resolved from it. The web creates an `IServiceScope` per job. The CLI and WinForms keep one global catalog (their scope is the process).
- `DiskService` is a singleton that remembers WSL mount roots for the session; on Linux the same role is played by the mount journal, so the web asks `IPartitionMounter`, not `DiskService`.
- The catalog file name is `<normalized-serial>-<size>.db`. Opening it creates it with the existing schema. `SQLite` WAL mode stays; the three files `.db`, `-wal`, `-shm` are one catalog and are downloaded after a checkpoint (`PRAGMA wal_checkpoint(TRUNCATE)`).
- Windows keeps `catalog.db` as "the catalog" with no change in behaviour unless the person turns on "one file per disk" (`CATALOG_MODE=perdisk`), so the PC keeps its single combined catalog by default.

### 15.5 Web security checklist
- Bootstrap and all scripts are served from `wwwroot` (no CDN): the Pi may have no internet, and no third party sees the page.
- Headers: `Content-Security-Policy: default-src 'self'`, `X-Content-Type-Options: nosniff`, `Referrer-Policy: no-referrer`, `X-Frame-Options: DENY`.
- Cookie `Secure` only when HTTPS is on (otherwise the browser would drop it on plain HTTP).
- Host header allow-list: `localhost`, the hostname, the IPs of the machine; protects the Windows localhost server from DNS-rebinding.
- Deleting and moving always require the approval code and the second confirmation; **the server recomputes the code from the stored plan**, never trusts the code the browser sends beyond comparing it.
- Download of a catalog streams a copy made with `VACUUM INTO` (a consistent snapshot), not the live file.
- Request size limits, no file upload except a catalog `.db` to merge (size limit, opened read-only with `PRAGMA quick_check` first).

## 16. Operations on the Pi

| Topic | Decision |
|---|---|
| Logs | Console logger to journald (`journalctl -u recovery-toolkit`), plus the existing log file in `LOG_DIR` rotated by size (10 files of 10 MB). |
| Clock | The Pi has no real-time clock. Time comes from `systemd-timesyncd` (default); the job page shows a warning when the system clock is before 2026, because `first_seen`/`last_seen` would be wrong. Copied files keep their original modified time, so the data is unaffected. |
| SD card wear | Catalogs, `jobs.db` and logs on a dedicated app disk when present (decision 6). SQLite `synchronous=NORMAL`, WAL, no per-file transactions (the scan already batches). |
| Memory | The consolidation plan holds the whole catalog in memory (about 200 to 300 MB per million files, section 3.7). On a Pi with 4 GB that limits a combined plan to roughly 5 million files; the Copy page shows the file count and refuses above a configured limit with advice to plan on the PC. Per-disk work is not affected. |
| Power | Bus-powered disks need a powered USB hub. `dmesg` under-voltage lines are shown on the Disks page as a warning (read from `/sys/devices/platform/soc/soc:firmware/get_throttled` when it exists). |
| Updates | `deploy/linux/update.sh <publish.zip>` stops the unit, swaps `/opt/recovery-toolkit`, keeps `/etc/recovery-toolkit` and `/var/lib/recovery-toolkit`, starts the unit, and restores the previous folder if the service does not answer `/healthz` in 30 s. Jobs are `interrupted` and offered for resume afterwards. |
| Shutdown | The service stops jobs cleanly on `SIGTERM` (no new files, current file's `.rtpart` is kept), unmounts what it mounted, and the unit has `TimeoutStopSec=120`. The Home page has "Shut down the Pi" (two-step, calls `sudo shutdown`, allowed by a second narrow sudoers line) so disks are not pulled from a running system. |
| Backups of settings | `/etc/recovery-toolkit` (small) is part of the README's "what to back up". Catalogs are the valuable data and can be downloaded at any time. |
| Uninstall | `deploy/linux/uninstall.sh`: removes unit, helper and sudoers; asks before touching catalogs. |

## 17. Build, CI and repository work

- `.gitattributes` first (M1 step 1).
- **Targets:** `RecoveryBLL.Tests` becomes `net10.0`; tests that need Windows (`WindowsProtectedLocations`, LocalDB) are tagged `[Trait("os","windows")]` and skipped elsewhere, so the same suite runs on Ubuntu.
- **GitHub Actions** (`.github/workflows/build.yml`): jobs `windows-latest` (build all, test) and `ubuntu-latest` (build all except `RecoveryUI`, test, `dotnet publish -r linux-arm64`, upload artifact). This replaces "I cannot run .NET here": every push gets a real Linux result. SQL Server tests stay opt-in.
- Solution: `data-recovery.slnx` gets the new projects; `RecoveryUI` builds only on Windows (`Condition` on OS) until it is removed.
- Package additions: `RecoveryWeb` uses only ASP.NET Core (in the shared framework), `Microsoft.AspNetCore.SignalR` (in the framework), no front-end build tools (no Node, no npm): Bootstrap and a small `site.js` are checked in as static files. No new package in the DAL.
- Branch rules: work on `web-linux`, small commits per step, the first line of the commit says the milestone (`M1.3: IPathRules in BLL`). Commits only under Timo's own git identity.

## 18. Definition of done (whole project)

1. On a Pi 4: log in from a laptop, tick a USB partition, scan it, see the report, and find `<disk-id>.db` in the catalog folder.
2. The same catalog merges on the Windows PC with `rtcatalog merge` and the disk is recognised as the same disk (identity test passed on a real NTFS disk and a real exFAT disk).
3. A copy plan and a copy from two Pi-mounted sources to a destination disk, with a Linux name that Windows cannot hold being renamed and listed.
4. Nothing was ever written to a source disk (hash of first and last MB before and after, section 11), and a deletion needs both confirmations in the browser.
5. All tests green on Windows and Ubuntu; the sample-driven parser tests pass; the manual checklist in section 11 is ticked and the results written down.
6. PLAN.md section 10 and this file agree; `README.md` has "Run on a Raspberry Pi".
