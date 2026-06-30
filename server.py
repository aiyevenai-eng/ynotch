import os
import re
import json
import uuid
import tempfile
import threading
from datetime import datetime
from fastapi import FastAPI, HTTPException
from fastapi.responses import HTMLResponse, JSONResponse
from pydantic import BaseModel, Field
import yt_dlp
import mlx_whisper

app = FastAPI()

HISTORY_FILE = os.path.join(os.path.dirname(__file__), "history.json")
JOBS_FILE = os.path.join(os.path.dirname(__file__), "jobs.json")
MODEL_REPOS = {
    # 跑在 Apple Silicon GPU 上的 Whisper 模型，turbo 版兼顾精准与速度
    "quality": "mlx-community/whisper-large-v3-turbo",
    # 量化版更省内存、启动和推理更轻，适合短视频快速草稿
    "fast": "mlx-community/whisper-large-v3-turbo-q4",
}
MODEL_LABELS = {
    "quality": "高质量",
    "fast": "极速",
}
MAX_STORED_JOBS = 50
jobs = {}
model_lock = threading.Lock()
jobs_lock = threading.Lock()


def load_history():
    if os.path.exists(HISTORY_FILE):
        with open(HISTORY_FILE, "r", encoding="utf-8") as f:
            return json.load(f)
    return []


def save_to_history(entry):
    history = load_history()
    history.insert(0, entry)
    with open(HISTORY_FILE, "w", encoding="utf-8") as f:
        json.dump(history[:50], f, ensure_ascii=False, indent=2)


def load_jobs():
    if not os.path.exists(JOBS_FILE):
        return {}
    try:
        with open(JOBS_FILE, "r", encoding="utf-8") as f:
            saved = json.load(f)
    except (json.JSONDecodeError, OSError):
        return {}

    restored = {}
    for job_id, job in saved.items():
        if job.get("status") == "running":
            job["status"] = "error"
            job["error"] = "服务重启后，未完成的任务已中断，请重新提交。"
            job["msg"] = "任务已中断"
            job["progress"] = 0
        restored[job_id] = job
    return restored


def save_jobs():
    with jobs_lock:
        recent = list(jobs.items())[-MAX_STORED_JOBS:]
        with open(JOBS_FILE, "w", encoding="utf-8") as f:
            json.dump(dict(recent), f, ensure_ascii=False, indent=2)


def normalize_whitespace(text):
    return re.sub(r"[ \t]+", " ", text or "").strip()


def normalize_hotwords(hotwords):
    words = []
    for part in re.split(r"[,，、\n]+", hotwords or ""):
        word = part.strip()
        if word:
            words.append(word)
    return words[:30]


def build_initial_prompt(hotwords):
    prompt = "以下是普通话短视频内容，可能夹杂英文单词、产品名称、人名、品牌名和专业术语，请准确转录并保持自然标点。"
    words = normalize_hotwords(hotwords)
    if words:
        prompt += " 以下词语可能出现，请优先按这些写法识别：" + "、".join(words) + "。"
    return prompt


class _SilentLogger:
    """yt-dlp logger that swallows all output.

    Prevents yt-dlp from writing progress/messages to stdout/stderr, which
    raises [Errno 5] Input/output error when the launching terminal's pty
    has gone away (server is started with `&` from a .command window).
    """
    def debug(self, msg):
        pass

    def info(self, msg):
        pass

    def warning(self, msg):
        pass

    def error(self, msg):
        pass


def segments_to_srt(segments):
    def fmt(t):
        h = int(t // 3600)
        m = int((t % 3600) // 60)
        s = int(t % 60)
        ms = int((t - int(t)) * 1000)
        return f"{h:02}:{m:02}:{s:02},{ms:03}"
    lines = []
    for i, seg in enumerate(segments, 1):
        lines.append(str(i))
        lines.append(f"{fmt(seg['start'])} --> {fmt(seg['end'])}")
        lines.append(seg['text'].strip())
        lines.append("")
    return "\n".join(lines)


def run_extraction(job_id, url):
    j = jobs[job_id]

    def update(step, pct, msg=""):
        j["step"] = step
        j["progress"] = pct
        j["msg"] = msg
        save_jobs()

    try:
        update(1, 5, "正在解析链接...")

        urls = re.findall(r'https?://[^\s，。！？、]+', url)
        url_clean = urls[0] if urls else url.strip()
        if not re.match(r"^https?://", url_clean):
            raise ValueError("请输入有效的视频链接")
        j["url"] = url_clean

        update(2, 20, "正在下载音频...")

        download_error = [None]
        download_info = [None]

        def do_download(tmpdir_path):
            try:
                ydl_opts_inner = {
                    "format": "bestaudio/best",
                    "outtmpl": os.path.join(tmpdir_path, "audio.%(ext)s"),
                    "postprocessors": [{
                        "key": "FFmpegExtractAudio",
                        "preferredcodec": "wav",
                    }],
                    "postprocessor_args": ["-ar", "16000", "-ac", "1"],
                    "quiet": True,
                    "no_warnings": True,
                    "noprogress": True,
                    "logger": _SilentLogger(),
                    "socket_timeout": 30,
                    "retries": 3,
                    "fragment_retries": 3,
                }
                with yt_dlp.YoutubeDL(ydl_opts_inner) as ydl:
                    info = ydl.extract_info(url_clean, download=True)
                    download_info[0] = info
            except Exception as e:
                download_error[0] = e

        with tempfile.TemporaryDirectory() as tmpdir:
            dl_thread = threading.Thread(target=do_download, args=(tmpdir,), daemon=True)
            dl_thread.start()
            dl_thread.join(timeout=120)  # 最多等 2 分钟
            if dl_thread.is_alive():
                raise TimeoutError("音频下载超时（超过 2 分钟），请检查链接是否有效或网络是否正常")
            if download_error[0]:
                raise download_error[0]
            info = download_info[0]
            j["title"] = info.get("title", "未知标题") if info else "未知标题"

            update(3, 45, "音频预处理中...")

            audio_file = None
            for f in os.listdir(tmpdir):
                if f.endswith(".wav"):
                    audio_file = os.path.join(tmpdir, f)
                    break

            if not audio_file:
                raise Exception("音频下载失败")

            mode = j.get("mode", "quality")
            model_repo = MODEL_REPOS.get(mode, MODEL_REPOS["quality"])
            mode_label = MODEL_LABELS.get(mode, MODEL_LABELS["quality"])

            update(4, 70, f"语音识别中（Whisper · {mode_label} · GPU）...")
            # MLX 在 Apple Silicon GPU 上推理；model_lock 避免并发任务争用 GPU
            with model_lock:
                result = mlx_whisper.transcribe(
                    audio_file,
                    path_or_hf_repo=model_repo,
                    language="zh",
                    initial_prompt=build_initial_prompt(j.get("hotwords", "")),
                    temperature=0,
                    condition_on_previous_text=True,
                    word_timestamps=False,
                )

            update(5, 90, "字幕对齐中...")
            seg_list = result.get("segments", [])
            text = normalize_whitespace(result.get("text", ""))
            srt = segments_to_srt([
                {"start": s["start"], "end": s["end"], "text": normalize_whitespace(s["text"])}
                for s in seg_list
            ])

            update(6, 100, "完成！")

            j["status"] = "done"
            j["text"] = text
            j["srt"] = srt
            j["model"] = model_repo
            save_jobs()

            save_to_history({
                "id": job_id,
                "time": datetime.now().strftime("%Y-%m-%d %H:%M"),
                "url": url_clean,
                "title": j.get("title", "未知标题"),
                "text": text,
                "srt": srt,
                "mode": j.get("mode", "quality"),
                "model": model_repo,
                "hotwords": j.get("hotwords", ""),
            })

    except Exception as e:
        import traceback
        traceback.print_exc()
        j["status"] = "error"
        j["error"] = str(e)
        j["progress"] = 0
        j["msg"] = "任务失败"
        save_jobs()


class ExtractRequest(BaseModel):
    url: str
    mode: str = Field(default="quality")
    hotwords: str = Field(default="")


@app.post("/api/extract")
def start_extract(req: ExtractRequest):
    url = (req.url or "").strip()
    if not url:
        raise HTTPException(status_code=400, detail="请输入抖音视频链接")

    urls = re.findall(r'https?://[^\s，。！？、]+', url)
    url_clean = urls[0] if urls else url
    if not re.match(r"^https?://", url_clean):
        raise HTTPException(status_code=400, detail="请输入有效的视频链接")

    mode = req.mode if req.mode in MODEL_REPOS else "quality"
    hotwords = "\n".join(normalize_hotwords(req.hotwords))
    job_id = str(uuid.uuid4())
    jobs[job_id] = {
        "status": "running",
        "progress": 0,
        "step": 0,
        "msg": "",
        "text": "",
        "srt": "",
        "title": "",
        "url": url_clean,
        "mode": mode,
        "mode_label": MODEL_LABELS[mode],
        "hotwords": hotwords,
        "created_at": datetime.now().isoformat(timespec="seconds"),
    }
    save_jobs()
    t = threading.Thread(target=run_extraction, args=(job_id, url_clean), daemon=True)
    t.start()
    return {"job_id": job_id}


@app.get("/api/job/{job_id}")
def get_job(job_id: str):
    if job_id not in jobs:
        return JSONResponse({"error": "not found"}, 404)
    return jobs[job_id]


@app.get("/api/history")
def get_history():
    return load_history()


@app.delete("/api/history")
def delete_history():
    if os.path.exists(HISTORY_FILE):
        os.remove(HISTORY_FILE)
    return {"ok": True}


@app.get("/", response_class=HTMLResponse)
def index():
    with open(os.path.join(os.path.dirname(__file__), "index.html"), "r", encoding="utf-8") as f:
        return f.read()


if __name__ == "__main__":
    import uvicorn
    jobs.update(load_jobs())
    uvicorn.run(app, host="127.0.0.1", port=7860)
