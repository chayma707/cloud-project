"""VM Management Platform - REST API.

Validates every request, then forwards it to the VMware host agent, which is
the only component that talks to VMware Workstation.
"""

import os
import re
from typing import Literal

import httpx
from fastapi import Depends, FastAPI, HTTPException, Request
from fastapi.exceptions import RequestValidationError
from fastapi.responses import JSONResponse
from pydantic import BaseModel, ConfigDict, Field, field_validator, model_validator

AGENT_URL = os.getenv("AGENT_URL", "http://host.docker.internal:8765")
AGENT_PORT = httpx.URL(AGENT_URL).port or 80
AGENT_TOKEN = os.getenv("AGENT_TOKEN", "")
MAX_CPU = int(os.getenv("MAX_CPU", "8"))
MAX_MEMORY_MB = int(os.getenv("MAX_MEMORY_MB", "8192"))
MAX_DISK_GB = int(os.getenv("MAX_DISK_GB", "200"))
MIN_MEMORY_MB = 1024
MIN_DISK_GB = 10

# The same rule is enforced again by the agent, because names become folders.
NAME_PATTERN = re.compile(r"[A-Za-z][A-Za-z0-9-]{1,38}[A-Za-z0-9]")

app = FastAPI(title="VM Management Platform", version="1.0.0")


# ------------------------------------------------------------ request models
def check_memory(value: int | None) -> int | None:
    if value is not None and value % 4:
        raise ValueError("Memory must be a multiple of 4 MB (VMware requirement).")
    return value


class VmCreate(BaseModel):
    model_config = ConfigDict(extra="forbid")

    name: str
    cpu: int = Field(ge=1, le=MAX_CPU)
    memory_mb: int = Field(ge=MIN_MEMORY_MB, le=MAX_MEMORY_MB)
    disk_gb: int = Field(ge=MIN_DISK_GB, le=MAX_DISK_GB)
    source: Literal["iso", "template"] = "iso"

    _memory = field_validator("memory_mb")(check_memory)

    @field_validator("name")
    @classmethod
    def check_name(cls, value: str) -> str:
        if not NAME_PATTERN.fullmatch(value):
            raise ValueError(
                "Name must have 3 to 40 characters: letters, digits and hyphens. "
                "It must start with a letter and cannot end with a hyphen."
            )
        return value


class VmUpdate(BaseModel):
    model_config = ConfigDict(extra="forbid")

    cpu: int | None = Field(default=None, ge=1, le=MAX_CPU)
    memory_mb: int | None = Field(default=None, ge=MIN_MEMORY_MB, le=MAX_MEMORY_MB)
    disk_gb: int | None = Field(default=None, ge=MIN_DISK_GB, le=MAX_DISK_GB)

    _memory = field_validator("memory_mb")(check_memory)

    @model_validator(mode="after")
    def check_not_empty(self):
        if self.cpu is None and self.memory_mb is None and self.disk_gb is None:
            raise ValueError("Provide at least one setting to change.")
        return self


class PowerRequest(BaseModel):
    action: Literal["on", "shutdown", "reboot", "off", "reset", "suspend"]


# -------------------------------------------------------------- agent client
class Agent:
    """HTTP client for the VMware host agent."""

    def call(self, method: str, path: str, body: dict | None = None, timeout: float = 150):
        try:
            response = httpx.request(
                method,
                AGENT_URL + path,
                json=body,
                timeout=httpx.Timeout(timeout, connect=5),
                # Windows only accepts "localhost" as host name for this listener.
                headers={"X-Agent-Token": AGENT_TOKEN, "Host": f"localhost:{AGENT_PORT}"},
            )
        except httpx.TimeoutException:
            raise HTTPException(504, "The VMware host agent did not answer in time.")
        except httpx.HTTPError:
            raise HTTPException(503, "The VMware host agent is not reachable. Start it with start-agent.ps1.")
        try:
            data = response.json()
        except ValueError:
            raise HTTPException(503, "The VMware host agent is not reachable. Start it with start-agent.ps1.")
        if response.status_code == 401:
            raise HTTPException(502, "The agent refused the token. Restart the agent and the containers.")
        if response.is_error:
            raise HTTPException(response.status_code, data.get("error", "Unknown agent error."))
        return data


def get_agent() -> Agent:
    return Agent()


def valid_name(name: str) -> str:
    if not NAME_PATTERN.fullmatch(name):
        raise HTTPException(400, "Invalid VM name.")
    return name


@app.exception_handler(RequestValidationError)
async def validation_error(_: Request, error: RequestValidationError):
    """Turn validation errors into one readable sentence per field."""
    messages = []
    for item in error.errors():
        field = str(item["loc"][-1])
        text = item["msg"].removeprefix("Value error, ")
        messages.append(text if item["type"] == "value_error" else f"{field}: {text}")
    return JSONResponse(status_code=422, content={"detail": " ".join(messages)})


# -------------------------------------------------------------------- routes
@app.get("/api/health")
def health():
    """Liveness of the API itself (used by the Docker health check)."""
    return {"status": "ok"}


@app.get("/api/environment")
def environment(agent: Agent = Depends(get_agent)):
    """VMware version, available Ubuntu sources and resource limits."""
    info = agent.call("GET", "/health", timeout=15)
    info["limits"] = {
        "cpu": [1, min(MAX_CPU, info["host_cpus"])],
        "memory_mb": [MIN_MEMORY_MB, MAX_MEMORY_MB],
        "disk_gb": [MIN_DISK_GB, MAX_DISK_GB],
    }
    return info


@app.get("/api/vms")
def list_vms(agent: Agent = Depends(get_agent)):
    return agent.call("GET", "/vms")["vms"]


@app.post("/api/vms", status_code=201)
def create_vm(vm: VmCreate, agent: Agent = Depends(get_agent)):
    # Copying a template disk can take several minutes.
    return agent.call("POST", "/vms", vm.model_dump(), timeout=960)


@app.patch("/api/vms/{name}")
def update_vm(changes: VmUpdate, name: str = Depends(valid_name), agent: Agent = Depends(get_agent)):
    return agent.call("PATCH", f"/vms/{name}", changes.model_dump(exclude_none=True), timeout=330)


@app.delete("/api/vms/{name}")
def delete_vm(confirm: str = "", name: str = Depends(valid_name), agent: Agent = Depends(get_agent)):
    """The caller must repeat the VM name, so a stray request deletes nothing."""
    if confirm != name:
        raise HTTPException(400, "Type the exact VM name to confirm the deletion.")
    return agent.call("DELETE", f"/vms/{name}")


@app.post("/api/vms/{name}/power")
def power_vm(request: PowerRequest, name: str = Depends(valid_name), agent: Agent = Depends(get_agent)):
    return agent.call("POST", f"/vms/{name}/power", {"action": request.action})
