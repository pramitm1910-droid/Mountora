"use strict";

const desktop = document.querySelector(".finder-desktop");
const locations = [...desktop.querySelectorAll("[data-location]")];
const files = desktop.querySelector(".finder-files");
const back = desktop.querySelector(".back");
const feedback = desktop.querySelector(".feedback");
const cablePhoto = "Red cable.jpg";
const photos = {
  [cablePhoto]: "red-cable-thumb.png",
  "Keyboard detail.jpg": "keyboard-detail-thumb.png",
  "Studio light.jpg": "studio-light-thumb.png",
  "Desk reference.jpg": "keyboard-detail-thumb.png",
  "Camera test.jpg": "studio-light-thumb.png",
  "Studio portrait.jpg": "studio-light-thumb.png"
};
const library = {
  Android: {DCIM:[cablePhoto,"Keyboard detail.jpg","Studio light.jpg"],Download:["Desk reference.jpg"],Pictures:["Camera test.jpg"]},
  Mac: {Pictures:["Studio portrait.jpg"]}
};
let device = "Android", folder = "DCIM", selected = null;
let dragging = false;

function selectFile(item) {
  if (device !== "Android") return;
  selected = item.dataset.filename;
  for (const file of files.children) file.setAttribute("aria-pressed", String(file === item));
  for (const button of locations) button.classList.toggle("copy-target", button.dataset.location !== device);
  feedback.textContent = "Choose My Mac to copy to Pictures.";
}

function navigate(target, path = "", arrival = "") {
  device = target;
  folder = path;
  selected = null;
  dragging = false;
  renderFinder(arrival);
}

function copyTo(target) {
  if (!selected || device !== "Android" || target !== "Mac") return false;
  const destination = "Pictures";
  const entries = library[target][destination];
  let name = selected, suffix = 1;
  while (entries.includes(name)) name = selected.replace(/\.jpg$/, " copy " + suffix++ + ".jpg");
  photos[name] = photos[selected];
  entries.push(name);
  navigate(target, destination, name);
  return true;
}

for (const button of locations) {
  const target = button.dataset.location;
  button.addEventListener("click", () => { if (!copyTo(target)) navigate(target); });
  button.addEventListener("dragover", event => {
    if (!dragging || target === device) return;
    event.preventDefault();
    event.dataTransfer.dropEffect = "copy";
    button.classList.add("over-target");
  });
  button.addEventListener("dragleave", () => button.classList.remove("over-target"));
  button.addEventListener("drop", event => {
    event.preventDefault();
    if (dragging) copyTo(target);
  });
}

function renderFinder(arrival = "") {
  desktop.querySelector("#folder-title").textContent = folder || (device === "Mac" ? "My Mac" : "Android");
  desktop.querySelector(".folder-path").textContent = (device === "Mac" ? "My Mac" : device) + " / " + (folder || "Internal storage");
  back.disabled = !folder;
  for (const button of locations) {
    button.setAttribute("aria-current", button.dataset.location === device ? "location" : "false");
    button.classList.remove("copy-target", "over-target");
  }
  feedback.textContent = folder ? (device === "Android" ? "Drag a photo onto My Mac, or select it and choose My Mac." : "View your copies here. Android is read-only.") : "";
  files.replaceChildren();
  for (const name of folder ? library[device][folder] : Object.keys(library[device])) {
    const preview = Boolean(folder) && device === "Mac";
    const item = document.createElement(preview ? "div" : "button");
    if (!preview) item.type = "button";
    item.textContent = name;
    files.append(item);
    if (!folder) {
      item.className = "finder-folder";
      item.addEventListener("click", () => { navigate(device, name); files.firstElementChild?.focus({preventScroll:true}); });
      continue;
    }
    item.className = "finder-file";
    item.dataset.filename = name;
    item.draggable = !preview;
    const thumb = document.createElement("img");
    thumb.className = "file-print";
    thumb.src = "assets/" + photos[name];
    thumb.alt = "";
    thumb.draggable = false;
    item.prepend(thumb);
    if (preview) item.tabIndex = -1;
    else {
      item.setAttribute("aria-pressed", "false");
      item.addEventListener("click", event => {
        selectFile(item);
        if (event.detail === 0) locations.find(button => button.dataset.location === "Mac").focus();
      });
    }
    if (name === arrival) {
      item.classList.add("just-copied");
      item.focus({preventScroll:true});
      const pane = desktop.querySelector(".finder-content");
      pane.scrollTop = Math.max(0, item.offsetTop + item.offsetHeight - pane.clientHeight);
      feedback.textContent = "Copied " + name + " to " + (device === "Mac" ? "My Mac" : device) + " / " + folder + ".";
    }
  }
}
back.addEventListener("click", () => { navigate(device); files.firstElementChild?.focus({preventScroll:true}); });
files.addEventListener("dragstart", event => {
  const item = event.target.closest(".finder-file");
  if (!item || device !== "Android") return;
  dragging = true;
  selectFile(item);
  event.dataTransfer.setData("text/plain", selected);
  event.dataTransfer.effectAllowed = "copy";
});
files.addEventListener("dragend", () => {
  dragging = false;
  locations.forEach(button => button.classList.remove("over-target"));
});

// Only the print captures a touch drag. Swiping elsewhere still scrolls the file list.
let touch = null;
files.addEventListener("pointerdown", event => {
  if (device !== "Android" || event.pointerType !== "touch" || !event.isPrimary || !event.target.matches(".file-print")) return;
  touch = {id:event.pointerId, item:event.target.closest("button"), x:event.clientX, y:event.clientY};
  event.target.setPointerCapture(event.pointerId);
});
function targetAt(event) {
  return document.elementFromPoint(event.clientX,event.clientY)?.closest(".copy-target");
}
files.addEventListener("pointermove", event => {
  if (touch?.id !== event.pointerId) return;
  if (!touch.print) {
    if (Math.hypot(event.clientX-touch.x,event.clientY-touch.y) < 8) return;
    selectFile(touch.item);
    touch.print = touch.item.querySelector("img").cloneNode();
    touch.print.className = "drag-print";
    document.body.append(touch.print);
  }
  touch.print.style.transform = `translate(${event.clientX+8}px,${event.clientY-45}px)`;
  const destination = targetAt(event);
  locations.forEach(button => button.classList.toggle("over-target",button === destination));
});
function finishTouch(event) {
  if (touch?.id !== event.pointerId) return;
  const destination = touch.print && event.type === "pointerup" && targetAt(event);
  touch.print?.remove();
  touch = null;
  locations.forEach(button => button.classList.remove("over-target"));
  if (destination) copyTo(destination.dataset.location);
}
files.addEventListener("pointerup",finishTouch);
files.addEventListener("pointercancel",finishTouch);
renderFinder();
