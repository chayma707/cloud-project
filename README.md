# VM Management Platform

A web platform for an administrator to manage Ubuntu 22.04 virtual machines on
VMware Workstation: create, list, edit, start, shut down, reboot, suspend and
delete.

![VM list](docs/screenshots/vm-list.png)

## How it works

```mermaid
flowchart LR
    B[Browser] -->|HTTP :8080| F[Frontend<br>nginx]
    subgraph Docker Compose
        F -->|/api| A[Backend<br>FastAPI]
    end
    subgraph Windows host
        G[Host agent<br>PowerShell] --> V[vmrun<br>vmware-vdiskmanager]
        V --> W[VMware Workstation VMs]
    end
    A -->|HTTP :8765 + token| G
```

Docker runs only the web interface and the API. It does not create or manage the
VMs. A Linux container cannot execute VMware's Windows programs, so a small agent
runs on the host and calls VMware's official command-line tools. Details and design
choices are in [docs/architecture.md](docs/architecture.md).

| Folder or file | Content |
|---|---|
| `frontend/` | Web page (HTML, CSS, JavaScript) and nginx configuration |
| `backend/` | REST API (Python, FastAPI) and its automated tests |
| `host-agent/` | PowerShell agent that controls VMware |
| `Dockerfile` | One stage per image: `backend`, `frontend`, `tests` |
| `docker-compose.yml` | Services, ports and environment variables |
| `.env.example` | Configuration template, without secrets |
| `docs/` | Architecture, interface mock-up, demonstration guide, slides and [demo video](docs/presentation/demo.mp4) |

## Prerequisites

- Windows 10 or 11 with VMware Workstation 17.5 or newer
- Docker Desktop, running
- An Ubuntu 22.04 ISO, from <https://releases.ubuntu.com/22.04/>
- About 25 GB of free disk space per installed VM

Python and Node.js are not required.

## Installation

Run these commands in PowerShell, from the project folder.

1. Create the configuration. This writes `.env` with a random token, and finds the
   Ubuntu ISO if it is in your Downloads folder.

   ```powershell
   powershell -ExecutionPolicy Bypass -File .\setup.ps1
   ```

2. Open `.env` and check `UBUNTU_ISO`.

## Execution

1. Start the host agent, and keep its window open:

   ```powershell
   powershell -ExecutionPolicy Bypass -File .\start-agent.ps1
   ```

2. In a second window, build and start the containers:

   ```powershell
   docker compose up -d --build
   ```

3. Open <http://localhost:8080>.

To stop the platform, run `docker compose down` and press Ctrl+C in the agent
window. The VMs are not affected.

## Configuration

| Variable in `.env` | Meaning | Default |
|---|---|---|
| `AGENT_TOKEN` | Secret shared by the backend and the agent | generated |
| `AGENT_PORT`, `WEB_PORT` | Local ports | `8765`, `8080` |
| `VMWARE_DIR` | VMware Workstation folder | standard folder |
| `VM_ROOT` | Folder of the managed VMs | `%USERPROFILE%\VM-Platform` |
| `UBUNTU_ISO` | Ubuntu 22.04 installation image | found by `setup.ps1` |
| `TEMPLATE_VMX` | Optional template, see below | empty |
| `START_MODE` | `nogui` (background) or `gui` (VMware window) | `nogui` |
| `MAX_CPU`, `MAX_MEMORY_MB`, `MAX_DISK_GB` | Largest VM allowed | `8`, `8192`, `200` |

After a change, restart the agent and run `docker compose up -d` again.

## Creating Ubuntu VMs

**From the ISO.** The platform creates the VM with the Ubuntu 22.04 installer
inserted. Start it, then open its `.vmx` file in VMware Workstation
(File > Open) to see the screen and complete the installation.

![Ubuntu 22.04 installer in a VM created by the platform](docs/screenshots/ubuntu-guest.png)

**From a template.** The new VM is a full copy with Ubuntu already installed. To
prepare the template once:

1. Create a VM from the ISO, for example `ubuntu-template`, and install Ubuntu.
2. Inside Ubuntu, install VMware Tools. Clean shutdown and reboot need it:
   `sudo apt install open-vm-tools-desktop`
3. Shut the VM down, and close its tab in VMware Workstation.
4. Set `TEMPLATE_VMX` in `.env` to its `.vmx` path, then restart the agent.

Copies share the template's hostname, user and password. Change them in each copy.
Do not delete the template from the platform while you still need it.

## What can be changed, and when

| Setting | Running or suspended | Powered off |
|---|---|---|
| CPU, RAM | No: VMware reads the virtual hardware at start | Yes |
| Disk size | No: the disk file is in use | Can only be enlarged |
| Name | No | No: it identifies the VM and its folder |

After enlarging the disk of an installed VM, extend the partition inside Ubuntu too.

| Action | Effect | Requires |
|---|---|---|
| Shut down, Reboot | Clean stop or restart by Ubuntu | VMware Tools in the VM, and Ubuntu fully started |
| Power off, Reset | Immediate, like cutting the power | Nothing |
| Suspend | Saves the memory to disk; Start resumes | Nothing |

## Testing

### Automated tests

They check validation, confirmation and error handling with a simulated agent, so
VMware is not needed:

```powershell
docker compose run --rm --build tests
```

### Testing the VM operations

| # | Operation | Expected result |
|---|---|---|
| 1 | New VM, name `my vm` | Error: invalid name |
| 2 | New VM, 10000 GB disk | Error: value out of range |
| 3 | New VM `test-01`, 2 CPU, 2048 MB, 20 GB | Listed as Powered off |
| 4 | New VM `test-01` again | Error: name already exists |
| 5 | Edit `test-01`: 4096 MB | RAM shows 4 GB |
| 6 | Start | Status Powered on |
| 7 | Edit while it runs | Fields locked, with an explanation |
| 8 | Suspend, then Start | Suspended, then Powered on |
| 9 | Shut down (with VMware Tools), or Power off | Powered off |
| 10 | Delete, type the name | VM and its folder removed |

## Security

- The page and the agent accept connections from this computer only. The page has no
  login, so do not expose it on a network.
- The agent requires a secret token, stored in `.env`, which Git ignores.
- The agent only touches VMs inside `VM_ROOT`; your other VMs are neither listed nor
  modified.
- Names are validated by both the backend and the agent.

## Troubleshooting

| Message | Solution |
|---|---|
| Host agent is not reachable | Run `start-agent.ps1` and keep the window open |
| The agent refused the token | Restart the agent, then `docker compose up -d` |
| VM is open in VMware Workstation | Close the VM's tab there, then retry |
| VMware Tools is not running, or the request has not finished | Wait for Ubuntu to start, install Tools, or use Power off |
| Port already in use | Change `WEB_PORT` or `AGENT_PORT` in `.env` |
