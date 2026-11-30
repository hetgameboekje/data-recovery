# Web + Linux/Pi version: detailed plan

Status: plan, nothing built yet. Decided 2026-11-30. Summary lives in [PLAN.md](../PLAN.md) section 10; this file is the working document.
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

**M1: DAL split and Linux providers**
1. Add `.gitattributes` (`* text=auto`, `*.sh text eol=lf`, `*.sln* text eol=crlf`) so line endings stop showing as changes. Do this first, in its own commit.
2. Create `RecoveryDAL.Windows`; move the Windows files; keep names and namespaces working.
3. `RecoveryDAL` → `net10.0`; fix what no longer compiles.
4. Section 4 model changes; `PathSafetyValidator` without drive letters.
5. `RecoveryDAL.Linux`: `LsblkParser`, providers, `LinuxProtectedLocations`, `IPartitionMounter`, helper script, default folders.
6. `AddRecoveryPlatform`; make `RecoveryCli` `net10.0` and run on both OSes.
7. Tests from section 9 (parsers, protected locations, validator).
   Done when: the CLI builds for `win-x64` and `linux-arm64`, tests are green, and `rtcatalog disks` on the Pi lists the real disks and partitions.

**M2: Web foundation**
`RecoveryWeb` project, Setup/Login, layout (Bootstrap), Home, Disks, `JobRunner` + SignalR, Scan page, per-disk catalogs. Done when: on the Pi, log in, tick a partition, press Start, see live progress, and find `<disk-id>.db` in `CATALOG_DIR`.

**M3: Report, Copy, Catalogs**
Report (per disk and combined), Copy (plan, start, resume), Catalogs page (download, combine). `WebDeletionConfirmer`. Done when the three-step flow from the README works in the browser.

**M4: Disk map, Junk, Cleanup, Settings** (CSS blocks, two-step delete, undo).

**M5: Deployment**
`deploy/linux/`, publish scripts, README section "Run on a Raspberry Pi", retire `RecoveryUI` (remove from the solution once feature parity is confirmed).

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
- [ ] Throughput: hash speed on the Pi 4 for HDD and for SSD, noted in PLAN.md.

## 12. Risks
| Risk | Mitigation |
|---|---|
| I cannot build or run .NET in the assistant environment | Small steps, Timo runs build/test and returns the output; Pi tests by hand |
| Volume identity differs between Windows and Linux | `VolumeSerial.Normalize` + real-disk check (section 4.5) before merging catalogs from both |
| Mount helper is a root-level entry point | Fixed options, strict argument checks, tests, narrow sudoers rule |
| Pi under-voltage with bus-powered disks | Powered USB hub; mention in the README |
| Web UI exposes delete operations on the LAN | Login, CSRF, two-step delete, listen on LAN only on the Pi |
| Per-disk catalogs hide cross-disk duplicates | Combined catalog for Report/Copy (section 7) |
| Windows-only assumptions hidden in the BLL | File list in section 1, tests with Linux-style paths |

## 13. Open questions
1. Per-disk catalogs: is the interpretation in section 7 right (one `.db` per source disk, merged for reports)?
2. Is there room for a combined catalog on the Pi, or should combining always happen on the PC?
3. Should `RecoveryUI` be removed from the solution at M5, or kept in the repo as archived code?
4. HTTPS on the LAN: needed at M5, or later?
