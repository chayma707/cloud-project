# Demonstration guide

About 7 minutes. Rehearse it once from start to finish.

## Before the presentation

1. Start Docker Desktop and wait until it is running.
2. Start the agent: `powershell -ExecutionPolicy Bypass -File .\start-agent.ps1`
3. Start the containers: `docker compose up -d --build`
4. Open <http://localhost:8080>. The header must say "Connected to VMware Workstation".
5. Have one VM ready with Ubuntu and VMware Tools installed, so that Shut down and
   Reboot are available. See "Creating Ubuntu VMs" in the README.
6. Close large applications: each VM uses real memory.

## Script

| Step | Do | Say |
|---|---|---|
| 1. Goal | Show the page | "An administrator manages Ubuntu 22.04 VMs on VMware from a browser." |
| 2. Architecture | Show the diagram in the README | "Docker runs the page and the API. A Windows agent calls VMware's official tools, because Docker cannot manage VMware itself." |
| 3. Validation | New VM, name `my vm`, Create | "Names and resources are checked in the page, and again in the API." |
| 4. Create | Name `demo-01`, 2 CPU, 2048 MB, 20 GB | "VMware creates the disk and the VM, with the Ubuntu 22.04 installer." |
| 5. Edit | Change the RAM to 4096 MB | "The VM is off, so its virtual hardware can change." |
| 6. Start | Start `demo-01`, then open Edit | "The fields are now locked, and the page explains why." |
| 7. Proof | Open `demo-01.vmx` in VMware Workstation | "This is a real VM, not a simulation." Close the tab again, choosing to keep it running. |
| 8. Power | Suspend, Start, Power off `demo-01`. Reboot the prepared VM | "Reboot is clean and needs VMware Tools. Power off is immediate." |
| 9. Delete | Delete `demo-01`, typing its name | "The confirmation prevents accidental removal." |
| 10. Tests | `docker compose run --rm --build tests` | "Automated tests cover validation and errors, without VMware." |

## Questions you may be asked

**Why not manage VMware directly from the container?**
The container runs Linux, and `vmrun.exe` is a Windows program that must run where
VMware is installed.

**What does Docker bring here?**
The page and the API run the same way on any computer, without installing Python or
nginx.

**What does the YAML file do?**
`docker-compose.yml` describes the two services: which image to build, the port, the
environment variables, and that the frontend waits until the backend is healthy.

**Why can't CPU and RAM change while the VM is running?**
They are virtual hardware, read when the VM starts. Some VMware products offer hot-add,
but only for increases and only if it was enabled beforehand.

**What is the difference between Shut down and Power off?**
Shut down asks Ubuntu to close properly, through VMware Tools. Power off cuts the power
and can lose unsaved data.

**How is it secured?**
It listens on the local computer only, the agent requires a secret token kept out of Git,
names are validated twice, and only one folder of VMs can be modified.

**What would you improve?**
A login with user roles, an automatic Ubuntu installation, and support for vSphere/ESXi
by replacing only the agent.

## If something goes wrong

- "Host agent is not reachable": the agent window was closed. Start it again.
- Edit or Delete says the VM is open in Workstation: close its tab there.
- A VM does not start: check the free memory, and give the VM 2048 MB or less.
