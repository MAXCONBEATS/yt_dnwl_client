import json
import os
from pathlib import Path

from yt_dlp import YoutubeDL


def download(
    url: str,
    format_name: str,
    destination_directory: str | None = None,
    cancel_flag_path: str | None = None,
) -> str:
    try:
        if destination_directory and destination_directory.strip():
            target_dir = Path(destination_directory).expanduser()
        else:
            target_dir = Path.home() / "Download" / "YtShareDownloader"
        target_dir.mkdir(parents=True, exist_ok=True)

        base_opts = {
            "noplaylist": True,
            "socket_timeout": 20,
            "retries": 2,
            "extractor_retries": 2,
            "nocheckcertificate": True,
        }

        def _progress_hook(_data):
            if cancel_flag_path and os.path.exists(cancel_flag_path):
                raise Exception("cancelled_by_user")

        if format_name == "mp3":
            # Download raw best audio. Conversion to mp3 is handled in Flutter
            # via embedded ffmpeg-kit, so we don't depend on system ffmpeg here.
            opts = {
                **base_opts,
                "format": "bestaudio/best",
                # Keep audio and video filenames distinct to avoid collisions.
                "outtmpl": str(target_dir / "%(title).180B.audio.%(ext)s"),
            }
        else:
            opts = {
                **base_opts,
                # Avoid merged formats that may require external ffmpeg in yt-dlp.
                "format": "best[ext=mp4]/best",
                "outtmpl": str(target_dir / "%(title).180B.video.%(ext)s"),
            }

        with YoutubeDL(opts) as ydl:
            ydl.add_progress_hook(_progress_hook)
            info = ydl.extract_info(url, download=True)
            if not info:
                return json.dumps({"ok": False, "error": "Не удалось получить информацию о видео"})

            title = info.get("title")
            file_path = None
            file_size = None
            req = info.get("requested_downloads") or []
            if req:
                first = req[0]
                file_path = first.get("filepath")
                file_size = first.get("filesize")
            if not file_path:
                file_path = ydl.prepare_filename(info)
                file_size = info.get("filesize")

            return json.dumps(
                {
                    "ok": True,
                    "title": title,
                    "filePath": file_path,
                    "sizeBytes": file_size,
                }
            )
    except Exception as exc:
        return json.dumps({"ok": False, "error": str(exc)})
