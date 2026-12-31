# Architecture

## User and environment

- **User:** one administrator, working on the computer that runs VMware.
- **Environment:** VMware Workstation 17 on Windows, guests running Ubuntu 22.04 LTS.
- **Operations:** create, list, edit, power management, delete.

## Components

| Component | Technology | Responsibility |
|---|---|---|
| Frontend | HTML, CSS, JavaScript, nginx | Shows the VMs, checks forms, sends requests |
| Backend | Python, FastAPI | REST API, validation, resource limits, clear errors |
| Host agent | PowerShell | Runs the VMware tools and reads the VM files |
| VMware tools | `vmrun`, `vmware-vdiskmanager` | Act on the VMs and their disks |

## Example: starting a VM

```mermaid
sequenceDiagram
    participant P as Web page
    participant B as Backend
    participant A as Host agent
    participant V as VMware
    P->>B: POST /api/vms/web-01/power {"action": "on"}
    B->>B: validate name and action
    B->>A: POST /vms/web-01/power + token
    A->>V: vmrun list (is it already running?)
    A->>V: vmrun start web-01.vmx nogui
    V-->>A: started
    A-->>B: new state of the VM
    B-->>P: 200, powered_on
```

## Design choices

**Why an agent on the host?** `vmrun.exe` is a Windows program, while the containers
run Linux. The agent keeps the VMware part where VMware is, and everything else stays
in Docker.

**Why not VMware's own REST service (`vmrest`)?** It cannot create a VM from an ISO,
choose a disk size or reboot a VM. The command-line tools cover all required operations.

**How is a VM created?** From the ISO, the agent creates the disk with
`vmware-vdiskmanager` and writes the `.vmx` file, the text file in which VMware
describes a VM. From a template, `vmrun clone` makes a full copy, and the agent then
sets the CPU, RAM and disk size.

**Why is there no database or Docker volume?** VMware is the single source of truth.
The list is read from VMware each time, so it also shows changes made outside the
platform.

**Why one request at a time in the agent?** Two operations can never modify the same VM
at once. The cost is that a long operation, such as a template copy, delays the others.
That is acceptable for a single administrator.

## REST API

| Method and path | Purpose |
|---|---|
| `GET /api/environment` | VMware version, Ubuntu sources, limits |
| `GET /api/vms` | List the VMs |
| `POST /api/vms` | Create: `name`, `cpu`, `memory_mb`, `disk_gb`, `source` |
| `PATCH /api/vms/{name}` | Edit: `cpu`, `memory_mb`, `disk_gb` |
| `POST /api/vms/{name}/power` | `on`, `shutdown`, `reboot`, `off`, `reset`, `suspend` |
| `DELETE /api/vms/{name}?confirm={name}` | Delete, with the name repeated |

Errors: 400 or 422 invalid value, 404 unknown VM, 409 impossible in the current state,
502 VMware error, 503 agent stopped, 504 timeout.

## Interface mock-up

```
+------------------------------------------------------------------+
| VM Management Platform                                  [New VM] |
| Connected to VMware Workstation                                  |
+------------------------------------------------------------------+
| ( success or error message )                                     |
| Name    OS            CPU  RAM   Storage  Status       Actions    |
| web-01  Ubuntu 22.04  2    4 GB  25 GB    Powered on   [Shut down]|
| db-01   Ubuntu 22.04  1    2 GB  20 GB    Powered off  [Start]    |
+------------------------------------------------------------------+

+--- New Ubuntu 22.04 VM ----------+   +--- Delete this VM? --------+
| Name        [______________]     |   | Type "db-01" to confirm    |
| Create from [ISO / Template]     |   | [______________]           |
| CPU [__]  RAM [____]  Disk [__]  |   |        [Cancel] [Delete VM]|
|             [Cancel] [Create VM] |   +----------------------------+
+----------------------------------+
```

## Known limits

- The page has no login, so it is only served to the local computer.
- Installing Ubuntu from the ISO is manual. A template avoids repeating it.
- Only VMs created in `VM_ROOT` are managed.
