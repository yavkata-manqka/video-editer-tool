const state = {
  uploadId: null,
  uploadDuration: 0,
  clips: [], // { clipId, sourceName, start, end, duration, url }
};

const el = (id) => document.getElementById(id);

const fileInput = el("file-input");
const uploadStatus = el("upload-status");
const trimPanel = el("trim-panel");
const previewPlayer = el("preview-player");
const startInput = el("start-input");
const endInput = el("end-input");
const trimStatus = el("trim-status");
const clipList = el("clip-list");
const joinBtn = el("join-btn");
const joinStatus = el("join-status");
const resultPanel = el("result-panel");
const resultPlayer = el("result-player");
const downloadLink = el("download-link");

function setStatus(node, message, kind) {
  node.textContent = message || "";
  node.className = "status" + (kind ? " " + kind : "");
}

function fmtTime(seconds) {
  const s = Math.max(0, seconds || 0);
  const m = Math.floor(s / 60);
  const rem = (s % 60).toFixed(1);
  return `${m}:${rem.padStart(4, "0")}`;
}

// ---------------------------------------------------------------------------
// Upload
// ---------------------------------------------------------------------------
fileInput.addEventListener("change", async () => {
  const file = fileInput.files[0];
  if (!file) return;

  setStatus(uploadStatus, `Uploading ${file.name}...`, "working");
  const formData = new FormData();
  formData.append("file", file);

  try {
    const res = await fetch("/api/upload", { method: "POST", body: formData });
    const data = await res.json();
    if (!res.ok) throw new Error(data.detail || "Upload failed");

    state.uploadId = data.upload_id;
    state.uploadDuration = data.duration;
    state.uploadName = data.original_name;

    previewPlayer.src = data.url;
    startInput.value = "0";
    startInput.max = data.duration.toFixed(1);
    endInput.value = data.duration.toFixed(1);
    endInput.max = data.duration.toFixed(1);

    trimPanel.hidden = false;
    setStatus(
      uploadStatus,
      `Uploaded "${data.original_name}" — duration ${fmtTime(data.duration)}`,
      "success"
    );
  } catch (err) {
    setStatus(uploadStatus, err.message, "error");
  }
});

el("use-current-start").addEventListener("click", () => {
  startInput.value = previewPlayer.currentTime.toFixed(1);
});

el("use-current-end").addEventListener("click", () => {
  endInput.value = previewPlayer.currentTime.toFixed(1);
});

// ---------------------------------------------------------------------------
// Trim
// ---------------------------------------------------------------------------
el("add-clip-btn").addEventListener("click", async () => {
  if (!state.uploadId) return;
  const start = parseFloat(startInput.value);
  const end = parseFloat(endInput.value);

  if (isNaN(start) || isNaN(end) || end <= start) {
    setStatus(trimStatus, "End time must be greater than start time.", "error");
    return;
  }

  setStatus(trimStatus, "Trimming clip...", "working");
  try {
    const res = await fetch("/api/trim", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ upload_id: state.uploadId, start, end }),
    });
    const data = await res.json();
    if (!res.ok) throw new Error(data.detail || "Trim failed");

    state.clips.push({
      clipId: data.clip_id,
      sourceName: data.source_name,
      start: data.start,
      end: data.end,
      duration: data.duration,
      url: data.url,
    });
    renderClipList();
    setStatus(trimStatus, `Clip added (${fmtTime(data.duration)}).`, "success");
  } catch (err) {
    setStatus(trimStatus, err.message, "error");
  }
});

// ---------------------------------------------------------------------------
// Clip list (reorder / remove)
// ---------------------------------------------------------------------------
function renderClipList() {
  clipList.innerHTML = "";
  state.clips.forEach((clip, index) => {
    const li = document.createElement("li");

    const info = document.createElement("div");
    info.className = "clip-info";
    info.innerHTML = `${index + 1}. ${fmtTime(clip.start)} &ndash; ${fmtTime(clip.end)} (${fmtTime(clip.duration)})<br>
      <span class="clip-source">from ${clip.sourceName || "upload"}</span>`;

    const actions = document.createElement("div");
    actions.className = "clip-actions";

    const upBtn = document.createElement("button");
    upBtn.textContent = "↑";
    upBtn.disabled = index === 0;
    upBtn.onclick = () => moveClip(index, -1);

    const downBtn = document.createElement("button");
    downBtn.textContent = "↓";
    downBtn.disabled = index === state.clips.length - 1;
    downBtn.onclick = () => moveClip(index, 1);

    const removeBtn = document.createElement("button");
    removeBtn.textContent = "Remove";
    removeBtn.onclick = () => removeClip(index);

    actions.append(upBtn, downBtn, removeBtn);
    li.append(info, actions);
    clipList.appendChild(li);
  });

  joinBtn.disabled = state.clips.length === 0;
}

function moveClip(index, delta) {
  const target = index + delta;
  if (target < 0 || target >= state.clips.length) return;
  const [item] = state.clips.splice(index, 1);
  state.clips.splice(target, 0, item);
  renderClipList();
}

function removeClip(index) {
  state.clips.splice(index, 1);
  renderClipList();
}

// ---------------------------------------------------------------------------
// Join / export
// ---------------------------------------------------------------------------
joinBtn.addEventListener("click", async () => {
  if (state.clips.length === 0) return;

  setStatus(joinStatus, "Joining clips... this can take a moment.", "working");
  joinBtn.disabled = true;

  try {
    const res = await fetch("/api/join", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ clip_ids: state.clips.map((c) => c.clipId) }),
    });
    const data = await res.json();
    if (!res.ok) throw new Error(data.detail || "Join failed");

    resultPlayer.src = data.url;
    downloadLink.href = `/api/download/${data.output_id}`;
    resultPanel.hidden = false;
    resultPanel.scrollIntoView({ behavior: "smooth" });
    setStatus(joinStatus, `Export ready (${fmtTime(data.duration)}).`, "success");
  } catch (err) {
    setStatus(joinStatus, err.message, "error");
  } finally {
    joinBtn.disabled = state.clips.length === 0;
  }
});

renderClipList();
