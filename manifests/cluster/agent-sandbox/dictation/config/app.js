"use strict";

const MAX_SECONDS = 120;
const PROVIDER_ID = "whisper-local";
const MODEL_ID = "large-v3-turbo";
const TRANSCRIBE_PATH = "/api/experimental/generate/transcription";
const HANDOFF_PATH = "/api/experimental/fs/write?location%5Bdirectory%5D=%2Fhome%2Fagent&path=.local%2Fshare%2Fopencode%2Fdictation-result.json";
const MIME_CANDIDATES = [
  "audio/webm;codecs=opus",
  "audio/webm",
  "audio/mp4",
  "audio/mp4;codecs=mp4a.40.2",
  "audio/ogg;codecs=opus",
];

const statusEl = document.getElementById("status");
const timerEl = document.getElementById("timer");
const recordEl = document.getElementById("record");
const hintEl = document.getElementById("hint");
const transcriptWrap = document.getElementById("transcript-wrap");
const transcriptEl = document.getElementById("transcript");
const copyEl = document.getElementById("copy");
const copiedEl = document.getElementById("copied");

let state = "idle";
let mediaRecorder = null;
let stream = null;
let chunks = [];
let startedAt = 0;
let timerId = null;
let autoStopId = null;

function setStatus(message, nextState) {
  statusEl.textContent = message;
  if (nextState) {
    statusEl.dataset.state = nextState;
  }
}

function formatElapsed(ms) {
  const seconds = Math.max(0, Math.floor(ms / 1000));
  return `${Math.floor(seconds / 60)}:${String(seconds % 60).padStart(2, "0")}`;
}

function updateUI() {
  recordEl.disabled = state === "starting" || state === "transcribing";
  recordEl.classList.toggle("recording", state === "recording");
  if (state === "idle") {
    recordEl.textContent = transcriptEl.value ? "Record again" : "Record";
  } else if (state === "starting") {
    recordEl.textContent = "Starting…";
  } else if (state === "recording") {
    recordEl.textContent = "Stop & transcribe";
  } else if (state === "transcribing") {
    recordEl.textContent = "Transcribing…";
  } else if (state === "error") {
    recordEl.textContent = "Try again";
  }
}

function setState(next) {
  state = next;
  updateUI();
}

function stopStream() {
  if (stream) {
    for (const track of stream.getTracks()) {
      track.stop();
    }
    stream = null;
  }
}

function clearTimers() {
  if (timerId !== null) {
    clearInterval(timerId);
    timerId = null;
  }
  if (autoStopId !== null) {
    clearTimeout(autoStopId);
    autoStopId = null;
  }
}

function pickMimeType() {
  if (typeof window.MediaRecorder === "undefined") {
    return "";
  }
  if (typeof window.MediaRecorder.isTypeSupported === "function") {
    for (const candidate of MIME_CANDIDATES) {
      if (window.MediaRecorder.isTypeSupported(candidate)) {
        return candidate;
      }
    }
  }
  return "";
}

function extensionFor(mime) {
  const base = String(mime || "").split(";")[0].trim().toLowerCase();
  if (base === "audio/mp4" || base === "audio/m4a" || base === "audio/x-m4a") return "m4a";
  if (base === "audio/ogg" || base === "audio/opus") return "ogg";
  if (base === "audio/wav" || base === "audio/x-wav") return "wav";
  return "webm";
}

function showError(message) {
  clearTimers();
  stopStream();
  setStatus(message, "error");
  setState("error");
}

async function startRecording() {
  if (state === "starting" || state === "recording" || state === "transcribing") {
    return;
  }
  if (!navigator.mediaDevices || typeof navigator.mediaDevices.getUserMedia !== "function") {
    showError("Microphone capture is not available in this browser. Use HTTPS and a current browser.");
    return;
  }
  setState("starting");
  setStatus("Waiting for microphone permission…", "idle");
  copiedEl.hidden = true;
  let nextStream;
  try {
    nextStream = await navigator.mediaDevices.getUserMedia({
      audio: {
        channelCount: 1,
        echoCancellation: true,
        noiseSuppression: true,
        autoGainControl: true,
      },
    });
  } catch (err) {
    const reason = err && err.name ? `${err.name}: ${err.message || "microphone access was denied"}` : String(err);
    showError(`Microphone unavailable or permission denied (${reason}).`);
    return;
  }
  if (state !== "starting") {
    for (const track of nextStream.getTracks()) track.stop();
    return;
  }
  stream = nextStream;
  const mime = pickMimeType();
  try {
    mediaRecorder = mime
      ? new MediaRecorder(stream, { mimeType: mime, audioBitsPerSecond: 32000 })
      : new MediaRecorder(stream);
  } catch (err) {
    showError(`Could not start recording (${err && err.message ? err.message : String(err)}).`);
    return;
  }
  chunks = [];
  mediaRecorder.ondataavailable = (event) => {
    if (event.data && event.data.size > 0) {
      chunks.push(event.data);
    }
  };
  mediaRecorder.onerror = (event) => {
    const err = event && event.error ? event.error : "recorder error";
    showError(`Recording failed (${err && err.message ? err.message : String(err)}).`);
  };
  mediaRecorder.onstop = () => {
    const recorder = mediaRecorder;
    mediaRecorder = null;
    clearTimers();
    stopStream();
    const finalMime = (recorder && recorder.mimeType) || mime || "audio/webm";
    const blob = new Blob(chunks, { type: finalMime });
    chunks = [];
    if (state !== "recording" && state !== "transcribing") {
      return;
    }
    if (!blob.size) {
      showError("No audio was recorded. Try again.");
      return;
    }
    transcribeBlob(blob);
  };

  startedAt = Date.now();
  timerEl.textContent = "0:00";
  mediaRecorder.start(1000);
  setState("recording");
  setStatus("Recording… tap Stop when finished", "recording");
  hintEl.textContent = `Recording up to ${Math.floor(MAX_SECONDS / 60)}:${String(MAX_SECONDS % 60).padStart(2, "0")}. The clip never leaves the sandbox and tailnet.`;
  timerId = setInterval(() => {
    const elapsed = Date.now() - startedAt;
    timerEl.textContent = formatElapsed(elapsed);
    if (elapsed >= MAX_SECONDS * 1000 && state === "recording") {
      stopRecording();
    }
  }, 250);
  autoStopId = setTimeout(() => {
    if (state === "recording") stopRecording();
  }, MAX_SECONDS * 1000);
}

function stopRecording() {
  if (state !== "recording" || !mediaRecorder) {
    return;
  }
  setState("transcribing");
  setStatus("Transcribing locally on bee-gpu-server…", "idle");
  try {
    mediaRecorder.stop();
  } catch (err) {
    showError(`Could not stop recording (${err && err.message ? err.message : String(err)}).`);
  }
}

function blobToBase64(blob) {
  return new Promise((resolve, reject) => {
    const reader = new FileReader();
    reader.onload = () => {
      const result = typeof reader.result === "string" ? reader.result : "";
      const comma = result.indexOf(",");
      if (comma < 0) {
        reject(new Error("could not encode audio"));
        return;
      }
      resolve(result.slice(comma + 1));
    };
    reader.onerror = () => reject(reader.error || new Error("could not read audio"));
    reader.readAsDataURL(blob);
  });
}

async function readJsonResponse(response) {
  const contentType = response.headers.get("content-type") || "";
  if (!contentType.includes("application/json")) {
    return null;
  }
  try {
    return await response.json();
  } catch (_err) {
    return null;
  }
}

async function transcribeBlob(blob) {
  setState("transcribing");
  setStatus("Transcribing locally on bee-gpu-server…", "idle");
  hintEl.textContent = "Whisper is running on bee-gpu-server. This usually takes a couple of seconds.";
  let body;
  try {
    const data = await blobToBase64(blob);
    body = {
      model: { providerID: PROVIDER_ID, id: MODEL_ID },
      audio: {
        data,
        mime: blob.type || "audio/webm",
        name: `dictation.${extensionFor(blob.type)}`,
      },
    };
  } catch (err) {
    showError(`Could not encode recording (${err && err.message ? err.message : String(err)}).`);
    return;
  }

  let response;
  try {
    response = await fetch(TRANSCRIBE_PATH, {
      method: "POST",
      credentials: "same-origin",
      headers: { "content-type": "application/json" },
      body: JSON.stringify(body),
    });
  } catch (_err) {
    showError("Network error while contacting the OpenCode server. Check the connection and try again.");
    return;
  }
  const data = await readJsonResponse(response);
  if (!response.ok || !data) {
    if (response.status === 401 || !data) {
      showError("OpenCode sign-in expired. Open OpenCode at / first, then reload this page and try again.");
    } else {
      const detail = (data && (data.error || data.message || data.text)) || `HTTP ${response.status}`;
      showError(`Transcription failed: ${typeof detail === "string" ? detail : JSON.stringify(detail)}`);
    }
    return;
  }
  const payload = data.data && typeof data.data === "object" ? data.data : data;
  const text = typeof payload.text === "string" ? payload.text.trim() : "";
  if (!text) {
    clearTimers();
    setState("idle");
    setStatus("No speech detected. Tap Record and try again.", "idle");
    hintEl.textContent = "Whisper returned an empty transcript.";
    return;
  }

  transcriptEl.value = text;
  transcriptWrap.hidden = false;
  setState("idle");
  const published = await publishResult(text);
  if (published) {
    setStatus("Transcribed. Return to OpenCode — it inserts automatically.", "ok");
    hintEl.textContent = "Switch back to your OpenCode tab and the transcript appears in the composer. You can also edit or copy it here.";
  } else {
    setStatus("Transcribed. Copy it and paste into OpenCode.", "ok");
    hintEl.textContent = "Could not hand the transcript to OpenCode automatically; use Copy, then paste in the composer.";
    try {
      await copyTranscript(true);
    } catch (_err) {
      // The Copy button is still available.
    }
  }
  transcriptEl.focus({ preventScroll: true });
}

async function publishResult(text) {
  const id =
    window.crypto && typeof window.crypto.randomUUID === "function"
      ? window.crypto.randomUUID()
      : `${Date.now()}-${Math.random().toString(36).slice(2)}`;
  const payload = JSON.stringify({ id, text, createdAt: Date.now() });
  try {
    const response = await fetch(HANDOFF_PATH, {
      method: "POST",
      credentials: "same-origin",
      headers: { "content-type": "application/octet-stream" },
      body: payload,
    });
    return response.ok;
  } catch (_err) {
    return false;
  }
}

async function copyTranscript(silent) {
  const text = transcriptEl.value;
  if (!text) return false;
  let ok = false;
  try {
    if (navigator.clipboard && typeof navigator.clipboard.writeText === "function") {
      await navigator.clipboard.writeText(text);
      ok = true;
    }
  } catch (_err) {
    ok = false;
  }
  if (!ok) {
    try {
      transcriptEl.focus();
      transcriptEl.select();
      ok = document.execCommand("copy");
    } catch (_err) {
      ok = false;
    }
  }
  if (ok) {
    copiedEl.hidden = false;
    if (!silent) {
      setStatus("Copied. Switch back to OpenCode and paste.", "ok");
    }
  } else if (!silent) {
    setStatus("Could not copy automatically. Select the transcript and copy it.", "error");
  }
  return ok;
}

recordEl.addEventListener("click", () => {
  if (state === "idle" || state === "error") {
    startRecording();
  } else if (state === "recording") {
    stopRecording();
  }
});

copyEl.addEventListener("click", () => {
  copyTranscript(false);
});

transcriptEl.addEventListener("input", () => {
  copiedEl.hidden = true;
});

window.addEventListener("pagehide", () => {
  clearTimers();
  if (mediaRecorder && state === "recording") {
    state = "idle";
    try {
      mediaRecorder.stop();
    } catch (_err) {
      // Page is going away.
    }
  }
  stopStream();
});

updateUI();
