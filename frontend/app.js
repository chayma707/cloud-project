"use strict";

const $ = (id) => document.getElementById(id);
const STATES = { powered_on: "Powered on", powered_off: "Powered off", suspended: "Suspended" };
const POWER = {
  on: ["Start", "Starting", "started"],
  shutdown: ["Shut down", "Shutting down", "shut down"],
  reboot: ["Reboot", "Rebooting", "rebooted"],
  suspend: ["Suspend", "Suspending", "suspended"],
  off: ["Power off", "Powering off", "powered off"],
  reset: ["Reset", "Resetting", "reset"],
};
const NEEDS_TOOLS = "Needs VMware Tools running inside Ubuntu";
const FIELDS = { cpu: "CPU", memory_mb: "RAM", disk_gb: "Disk" };

let environment = null;
let vms = [];
let editing = null;   // VM being edited, or null when creating
let deleting = null;
let busy = false;     // one operation at a time, like the agent

async function api(method, path, body) {
  const options = { method, headers: { "X-Requested-With": "vm-platform" } };
  if (body) {
    options.headers["Content-Type"] = "application/json";
    options.body = JSON.stringify(body);
  }
  let response;
  try {
    response = await fetch("/api" + path, options);
  } catch {
    throw new Error("The platform is not reachable. Check that the containers are running.");
  }
  const data = await response.json().catch(() => ({}));
  if (!response.ok) throw new Error(data.detail || `The server answered with error ${response.status}.`);
  return data;
}

function showMessage(kind, text) {
  $("message").className = kind;
  $("message").textContent = text;
  $("message").hidden = false;
}

// ---------------------------------------------------------------- VM table
function button(label, onClick, { disabled = false, title = "", className = "" } = {}) {
  const element = document.createElement("button");
  element.textContent = label;
  element.disabled = busy || disabled;
  element.title = title;
  element.className = className;
  element.addEventListener("click", onClick);
  return element;
}

function actionsFor(vm) {
  const power = (action, options) => button(POWER[action][0], () => changePower(vm, action), options);
  const buttons = [];
  if (vm.state === "powered_on") {
    const tools = { disabled: !vm.tools_running, title: vm.tools_running ? "" : NEEDS_TOOLS };
    buttons.push(power("shutdown", tools), power("reboot", tools), power("suspend"));
    buttons.push(power("off", { title: "Cuts the power immediately" }), power("reset", { title: "Restarts immediately" }));
  } else {
    buttons.push(power("on"));
  }
  const locked = vm.state !== "powered_off";
  const title = locked ? "Power off the VM first" : "";
  buttons.push(button("Edit", () => openForm(vm), { title: locked ? "Shows which settings are locked" : "" }));
  buttons.push(button("Delete", () => openDelete(vm), { disabled: locked, title, className: "danger" }));
  return buttons;
}

function render() {
  $("rows").replaceChildren(...vms.map((vm) => {
    const row = document.createElement("tr");
    const ram = vm.memory_mb % 1024 ? `${vm.memory_mb} MB` : `${vm.memory_mb / 1024} GB`;
    for (const text of [vm.name, vm.os, `${vm.cpu} vCPU`, ram, `${vm.disk_gb} GB`]) {
      row.insertCell().textContent = text;
    }
    const state = document.createElement("span");
    state.className = `state ${vm.state}`;
    state.textContent = STATES[vm.state];
    row.insertCell().append(state);
    const actions = document.createElement("div");
    actions.className = "actions";
    actions.append(...actionsFor(vm));
    row.insertCell().append(actions);
    return row;
  }));
  $("empty").hidden = !environment || vms.length > 0;
  $("new").disabled = busy || !environment;
}

let connectionLost = false;
async function refresh() {
  try {
    if (!environment || connectionLost) environment = await api("GET", "/environment");
    const latest = await api("GET", "/vms");
    if (JSON.stringify(latest) !== JSON.stringify(vms) || connectionLost || !latest.length) {
      vms = latest;
      render();
    }
    $("environment").textContent = `Connected to VMware Workstation ${environment.vmware_version.split(" ")[0]}`;
    if (connectionLost) $("message").hidden = true;
    connectionLost = false;
  } catch (error) {
    connectionLost = true;
    $("environment").textContent = "Not connected to VMware";
    showMessage("failure", error.message);
  }
}

// Runs one operation, then reports the result. Returns the error text, if any.
async function run(progress, success, operation) {
  busy = true;
  render();
  showMessage("progress", progress);
  let failure = null;
  try {
    await operation();
  } catch (error) {
    failure = error.message;
  }
  await refresh();
  busy = false;
  render();
  if (!connectionLost || failure) showMessage(failure ? "failure" : "success", failure || success);
  return failure;
}

function changePower(vm, action) {
  const [, doing, done] = POWER[action];
  const success = action === "reboot"
    ? `The reboot request was sent to ${vm.name}. If Ubuntu was still starting, wait a moment and try again.`
    : `${vm.name} was ${done}.`;
  return run(`${doing} ${vm.name}…`, success,
    () => api("POST", `/vms/${vm.name}/power`, { action }));
}

// ------------------------------------------------------ create / edit form
function openForm(vm) {
  editing = vm;
  const form = $("form");
  const locked = Boolean(vm) && vm.state !== "powered_off";
  form.reset();
  $("form-error").hidden = true;
  $("name-field").hidden = $("source-field").hidden = Boolean(vm);
  $("form-title").textContent = vm ? `Edit ${vm.name}` : "New Ubuntu 22.04 VM";
  $("form-submit").textContent = vm ? "Save changes" : "Create VM";
  $("form-submit").disabled = locked;
  $("form-note").textContent = !vm
    ? "The guest operating system is always Ubuntu 22.04 LTS."
    : locked
      ? "CPU, RAM and disk are virtual hardware: VMware reads them when the VM starts, so they cannot be changed while it is running or suspended. Shut the VM down first. The name is fixed after creation."
      : "Changes apply at the next start. A disk can be enlarged but never reduced. The name is fixed after creation.";

  form.source.replaceChildren(
    new Option("Installation image (ISO)", "iso"), new Option("Template (Ubuntu already installed)", "template"));
  form.source.options[0].disabled = !environment.iso_available;
  form.source.options[1].disabled = !environment.template_available;
  form.source.value = environment.template_available ? "template" : "iso";

  const values = vm || { cpu: 2, memory_mb: 4096, disk_gb: Math.max(25, Math.ceil(environment.template_disk_gb)) };
  for (const field of Object.keys(FIELDS)) {
    const [min, max] = environment.limits[field];
    form[field].value = values[field];
    form[field].disabled = locked;
    $(`${field}-hint`).textContent = `${min} to ${max}`;
  }
  $("form-dialog").showModal();
}

function checkForm(values) {
  if (!editing && !/^[A-Za-z][A-Za-z0-9-]{1,38}[A-Za-z0-9]$/.test(values.name)) {
    return "Enter a name of 3 to 40 letters, digits or hyphens. It must start with a letter and cannot end with a hyphen.";
  }
  if (!editing && vms.some((vm) => vm.name.toLowerCase() === values.name.toLowerCase())) {
    return `A VM named ${values.name} already exists.`;
  }
  for (const [field, label] of Object.entries(FIELDS)) {
    if (!(field in values)) continue;
    const [min, max] = environment.limits[field];
    if (!Number.isInteger(values[field]) || values[field] < min || values[field] > max) {
      return `${label} must be a whole number from ${min} to ${max}.`;
    }
  }
  if (values.memory_mb % 4) return "RAM must be a multiple of 4 MB.";
  if (editing && values.disk_gb < editing.disk_gb) return `The disk cannot be reduced below ${editing.disk_gb} GB.`;
  return null;
}

$("form").addEventListener("submit", async (event) => {
  event.preventDefault();
  if (busy) return;
  const form = event.target;
  const vm = editing;
  const values = {};
  for (const field of Object.keys(FIELDS)) {
    const value = form[field].value === "" ? NaN : Number(form[field].value);
    if (!vm || value !== vm[field]) values[field] = value;   // when editing, send changes only
  }
  if (!vm) Object.assign(values, { name: form.name.value.trim(), source: form.source.value });

  const problem = vm && !Object.keys(values).length ? "Nothing was changed." : checkForm(values);
  $("form-error").textContent = problem || "";
  $("form-error").hidden = !problem;
  if (problem) return;

  $("form-dialog").close();
  const failure = vm
    ? await run(`Updating ${vm.name}…`, `${vm.name} was updated.`, () => api("PATCH", `/vms/${vm.name}`, values))
    : await run(`Creating ${values.name}…`, `${values.name} was created.`, () => api("POST", "/vms", values));
  if (failure) {   // reopen with the user's values, so nothing is typed twice
    $("form-error").textContent = failure;
    $("form-error").hidden = false;
    $("form-dialog").showModal();
  }
});

// ----------------------------------------------------------------- deletion
function openDelete(vm) {
  deleting = vm;
  $("delete-form").reset();
  $("delete-name").textContent = vm.name;
  $("delete-form").querySelector(".danger").disabled = true;
  $("delete-dialog").showModal();
}

$("delete-form").confirm.addEventListener("input", (event) => {
  $("delete-form").querySelector(".danger").disabled = event.target.value !== deleting.name;
});

$("delete-form").addEventListener("submit", (event) => {
  event.preventDefault();
  const { name } = deleting;
  if (busy || event.target.confirm.value !== name) return;
  $("delete-dialog").close();
  run(`Deleting ${name}…`, `${name} was deleted.`,
    () => api("DELETE", `/vms/${name}?confirm=${encodeURIComponent(name)}`));
});

// ------------------------------------------------------------------ startup
document.querySelectorAll("[data-close]").forEach((element) =>
  element.addEventListener("click", () => element.closest("dialog").close()));
$("new").addEventListener("click", () => openForm(null));

async function poll() {
  if (!busy && !document.hidden) await refresh();
  setTimeout(poll, 5000);
}
poll();
