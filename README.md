# proxmox-prusa-connect-lxc

One-command installer for **Prusa Connect Local** on Proxmox VE.
It creates an **unprivileged Debian LXC container** and runs Prusa Connect Local as a systemd service – no cloud, no Prusa Account.

## Quick start

Run on the Proxmox host as root (via SSH):

```bash
bash -c "$(curl -fsSL https://raw.githubusercontent.com/dzeykop/proxmox-prusa-connect-lxc/main/prusa-connect-lxc.sh)"
```

> Always review a script before running it as root.

## What the script does

1. Checks: root, Proxmox host, amd64, internet connection
2. Warns if a Prusa Connect container already exists (running or stopped) – you can still install a second one, e.g. for testing; it then suggests a different name like `prusa-connect-test`
3. Asks for container ID, hostname, CPU, RAM, storage, disk, bridge, DHCP/static IP
4. Downloads the newest `prusa_connect_amd64` from [prusa3d/prusa-connect](https://github.com/prusa3d/prusa-connect) and verifies its SHA256 checksum
5. Downloads the newest Debian template (if needed) and creates the container
6. Installs the binary to `/opt/prusa-connect`, runs it as user `prusa-connect` via systemd
7. Shows the web address (port 8080) and the one-time setup code
8. Asks whether the container should start automatically at host boot (can be changed later under *Options → Start at boot*)
9. Removes the unfinished container automatically if anything fails

## Default settings

| Setting   | Recommended | Minimum |
|-----------|-------------|---------|
| CPU cores | 1           | 1       |
| RAM       | 512 MB      | 256 MB  |
| Disk      | 8 GB        | 4 GB    |

Print files are stored on the container disk – choose more space if you keep many G-codes.

## After the installation

1. Open `http://<container-ip>:8080` and enter the setup code
2. Create the admin account in the wizard
3. Add a printer: download the settings file, copy it to a USB drive, load it on the printer (Settings → Network → Prusa Connect). Firmware 6.4.0 or newer is required.

### Setup code lost before finishing the wizard?

The setup code is only needed **once**, for the first setup wizard. After you finish the wizard, the server no longer asks for it – you can ignore this section.

You only need it again if:

- you closed the terminal before entering the code in the wizard
- the container or the service restarted before you finished the wizard – every restart prints a **new** code, so the one shown by the installer no longer works

Show the current code with the [tools script](#tools-updates-and-setup-code) – choose **Show setup code** in the menu.

### Open a shell in the container

```bash
pct enter <CTID>
```

## Tools: updates and setup code

One script for everyday tasks. Run on the Proxmox host as root (via SSH):

```bash
bash -c "$(curl -fsSL https://raw.githubusercontent.com/dzeykop/proxmox-prusa-connect-lxc/main/prusa-connect-tools.sh)"
```

A menu at the start lets you choose:

- **Check for updates**
- **Show setup code**

Both list all LXC containers with number, name and status and recommend the Prusa Connect container (name contains *prusa*, *connect* or *local*) – just press **Enter** to confirm. While the script works, a spinner with elapsed seconds shows that it is still running.

### Check for updates

Prusa Connect Local is still beta (0.x) – configuration and API may change. The script never installs anything without your confirmation.

1. Shows the installed and the newest version – stops if you are up to date
2. Asks before installing and links the release notes
3. Takes a snapshot `pre_update_YYYYMMDD_HHMM` (snapshots need e.g. `local-lvm` or ZFS; without snapshot support it asks whether to continue with a file backup only)
4. Replaces the program, restarts the service and checks `/api/v1/health`
5. **Rolls back automatically** if anything fails
6. After a successful update: offers to delete snapshots from *earlier* updates – the snapshot of this update is kept

> A snapshot is not a backup – it lives on the same disk as the container.

### Show setup code

Shows the web address and the current setup code in **green**. If the wizard is already finished, it tells you that no code is needed; if the container or the service is not running, it tells you how to start it.

## Troubleshooting

| Message | Meaning |
|---------|---------|
| `No internet connection` | The Proxmox host cannot reach GitHub – check DNS/gateway |
| `Checksum mismatch` | The download is damaged – run the command again; nothing was installed |
| `Container has no network/DNS` | Check bridge, DHCP or static IP settings |
| `[ROLLBACK] ... removing unfinished container` | Installation failed; the half-created container was removed |
| `Setup code: not found` | Run the tools script and choose *Show setup code* |

## Changelog

**Tools script (prusa-connect-tools.sh)**

| Version | Changes |
|---------|---------|
| 1.0.0   | Replaces `prusa-connect-update.sh` and `prusa-connect-code.sh`: start menu *Check for updates* / *Show setup code*, container menu with recommendation, progress spinner |

**Installer (prusa-connect-lxc.sh)**

| Version | Changes |
|---------|---------|
| 1.4.0   | Warns before installing a second Prusa Connect container (also finds stopped ones); suggests a different hostname for a test container |
| 1.3.0   | Reliably shows IP address and setup code at the end (reads `setup_code=` from the log, always the newest one) |
| 1.2.0   | Asks at the end whether the container should start at boot |
| 1.1.0   | Visible progress: numbered steps [1/8]…[8/8], spinner with elapsed time, download progress bar, waiting timers, total install time |
| 1.0.1   | Own repository (proxmox-prusa-connect-lxc) |
| 1.0.0   | First release |

---
from JFFK
