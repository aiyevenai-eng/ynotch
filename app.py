import gradio as gr
import yt_dlp
import whisper
import os
import re
import json
import tempfile
from datetime import datetime

HISTORY_FILE = os.path.join(os.path.dirname(__file__), "history.json")

model = None

def load_model():
    global model
    if model is None:
        model = whisper.load_model("base")
    return model

def load_history():
    if os.path.exists(HISTORY_FILE):
        with open(HISTORY_FILE, "r", encoding="utf-8") as f:
            return json.load(f)
    return []

def save_history(entry):
    history = load_history()
    history.insert(0, entry)
    history = history[:50]  # 最多保留50条
    with open(HISTORY_FILE, "w", encoding="utf-8") as f:
        json.dump(history, f, ensure_ascii=False, indent=2)

def format_history_html(history):
    if not history:
        return "<div class='empty-history'>暂无历史记录</div>"
    html = ""
    for item in history:
        preview = item["text"][:80] + "..." if len(item["text"]) > 80 else item["text"]
        html += f"""
        <div class='history-item' onclick='selectHistory({repr(item["text"])})'>
            <div class='history-time'>{item["time"]}</div>
            <div class='history-url'>{item["url"][:60]}...</div>
            <div class='history-preview'>{preview}</div>
        </div>
        """
    return html

def extract_subtitles(url, progress=gr.Progress()):
    if not url or not url.strip():
        return "请输入抖音视频链接", gr.update()

    progress(0, desc="正在解析链接...")

    urls = re.findall(r'https?://[^\s，。！？、]+', url)
    if urls:
        url_clean = urls[0]
    else:
        url_clean = url.strip()

    try:
        progress(0.2, desc="正在下载音频...")

        with tempfile.TemporaryDirectory() as tmpdir:
            ydl_opts = {
                "format": "bestaudio/best",
                "outtmpl": os.path.join(tmpdir, "audio.%(ext)s"),
                "postprocessors": [{
                    "key": "FFmpegExtractAudio",
                    "preferredcodec": "mp3",
                    "preferredquality": "192",
                }],
                "quiet": True,
            }

            with yt_dlp.YoutubeDL(ydl_opts) as ydl:
                ydl.download([url_clean])

            audio_file = None
            for f in os.listdir(tmpdir):
                if f.endswith(".mp3"):
                    audio_file = os.path.join(tmpdir, f)
                    break

            if not audio_file:
                return "音频下载失败，请检查链接是否有效", gr.update()

            progress(0.5, desc="正在加载语音识别模型...")
            m = load_model()

            progress(0.7, desc="正在识别语音，请稍候...")
            result = m.transcribe(audio_file, language="zh")
            text = result["text"].strip()

            if not text:
                return "未识别到语音内容", gr.update()

            progress(0.95, desc="正在保存历史记录...")
            entry = {
                "time": datetime.now().strftime("%Y-%m-%d %H:%M"),
                "url": url_clean,
                "text": text,
            }
            save_history(entry)

            progress(1.0, desc="完成！")

            history = load_history()
            history_html = format_history_html(history)
            return text, gr.update(value=history_html)

    except Exception as e:
        return f"出错了：{str(e)}", gr.update()

def get_history_html():
    return format_history_html(load_history())

def clear_history():
    if os.path.exists(HISTORY_FILE):
        os.remove(HISTORY_FILE)
    return gr.update(value="<div class='empty-history'>暂无历史记录</div>")

CSS = """
@import url('https://fonts.googleapis.com/css2?family=Inter:wght@400;500;600&display=swap');

body, .gradio-container {
    font-family: 'Inter', sans-serif !important;
    background: #f5f5f7 !important;
}

.gradio-container {
    max-width: 1100px !important;
    margin: 0 auto !important;
    padding: 32px 24px !important;
}

.main-title {
    text-align: center;
    margin-bottom: 32px;
}

.main-title h1 {
    font-size: 2rem;
    font-weight: 600;
    color: #1d1d1f;
    margin-bottom: 6px;
}

.main-title p {
    color: #6e6e73;
    font-size: 1rem;
}

.card {
    background: white;
    border-radius: 18px;
    padding: 24px;
    box-shadow: 0 2px 12px rgba(0,0,0,0.06);
    margin-bottom: 20px;
}

#url-input textarea {
    border: 1.5px solid #e0e0e5 !important;
    border-radius: 12px !important;
    font-size: 0.95rem !important;
    padding: 12px 16px !important;
    transition: border-color 0.2s;
    resize: none;
}

#url-input textarea:focus {
    border-color: #0071e3 !important;
    outline: none !important;
}

#extract-btn {
    background: #0071e3 !important;
    color: white !important;
    border-radius: 12px !important;
    font-size: 1rem !important;
    font-weight: 500 !important;
    height: 52px !important;
    border: none !important;
    cursor: pointer !important;
    transition: background 0.2s !important;
}

#extract-btn:hover {
    background: #0077ed !important;
}

#output-text textarea {
    border: 1.5px solid #e0e0e5 !important;
    border-radius: 12px !important;
    font-size: 0.95rem !important;
    line-height: 1.7 !important;
    color: #1d1d1f !important;
    padding: 16px !important;
}

.section-label {
    font-size: 0.85rem;
    font-weight: 600;
    color: #6e6e73;
    text-transform: uppercase;
    letter-spacing: 0.05em;
    margin-bottom: 12px;
}

.history-item {
    padding: 14px 16px;
    border-radius: 12px;
    background: #f5f5f7;
    margin-bottom: 10px;
    cursor: pointer;
    transition: background 0.15s;
    border: 1.5px solid transparent;
}

.history-item:hover {
    background: #eaf1fb;
    border-color: #0071e3;
}

.history-time {
    font-size: 0.75rem;
    color: #6e6e73;
    margin-bottom: 4px;
}

.history-url {
    font-size: 0.8rem;
    color: #0071e3;
    margin-bottom: 6px;
    white-space: nowrap;
    overflow: hidden;
    text-overflow: ellipsis;
}

.history-preview {
    font-size: 0.88rem;
    color: #1d1d1f;
    line-height: 1.5;
}

.empty-history {
    text-align: center;
    color: #aeaeb2;
    padding: 40px 0;
    font-size: 0.9rem;
}

#clear-btn {
    background: transparent !important;
    color: #ff3b30 !important;
    border: 1.5px solid #ff3b30 !important;
    border-radius: 10px !important;
    font-size: 0.85rem !important;
    font-weight: 500 !important;
}

#clear-btn:hover {
    background: #fff0ee !important;
}

.progress-bar {
    border-radius: 8px !important;
}
"""

with gr.Blocks(css=CSS, title="抖音字幕提取") as demo:
    gr.HTML("""
    <div class='main-title'>
        <h1>🎵 抖音字幕提取</h1>
        <p>粘贴抖音分享链接，自动语音识别生成文字</p>
    </div>
    """)

    with gr.Row(equal_height=False):
        # 左侧主区域
        with gr.Column(scale=3):
            with gr.Group(elem_classes="card"):
                gr.HTML("<div class='section-label'>视频链接</div>")
                url_input = gr.Textbox(
                    elem_id="url-input",
                    placeholder="粘贴抖音分享文字或链接...",
                    show_label=False,
                    lines=3,
                )
                btn = gr.Button("提取字幕", elem_id="extract-btn", variant="primary")

            with gr.Group(elem_classes="card"):
                gr.HTML("<div class='section-label'>识别结果</div>")
                output = gr.Textbox(
                    elem_id="output-text",
                    show_label=False,
                    lines=12,
                    show_copy_button=True,
                    placeholder="字幕将在这里显示...",
                )

        # 右侧历史记录
        with gr.Column(scale=2):
            with gr.Group(elem_classes="card"):
                with gr.Row():
                    gr.HTML("<div class='section-label' style='margin-bottom:0;line-height:32px'>历史记录</div>")
                    clear_btn = gr.Button("清空", elem_id="clear-btn", size="sm")
                gr.HTML("<div style='margin-top:12px'></div>")
                history_display = gr.HTML(value=get_history_html)

    btn.click(fn=extract_subtitles, inputs=url_input, outputs=[output, history_display])
    url_input.submit(fn=extract_subtitles, inputs=url_input, outputs=[output, history_display])
    clear_btn.click(fn=clear_history, outputs=history_display)

if __name__ == "__main__":
    demo.launch()
