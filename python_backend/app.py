from __future__ import annotations

import os
from dataclasses import dataclass
from pathlib import Path
from typing import Literal

from fastapi import FastAPI, HTTPException
from pydantic import BaseModel, HttpUrl
from yt_dlp import YoutubeDL

app = FastAPI(title="yt-dlp local api")


class JobRequest(BaseModel):
    url: HttpUrl
    format: Literal["video", "mp3"]
    background: bool = True
    destinationDirectory: str | None = None


class JobResponse(BaseModel):
    status: Literal["downloading", "completed", "failed"]
    title: str | None = None
    sizeBytes: int | None = None
    filePath: str | None = None
    error: str | None = None


@dataclass
class DownloadResult:
    title: str | None
    size_bytes: int | None
    file_path: str | None


def _safe_dir(user_dir: str | None) -> Path:
    if user_dir:
        target = Path(user_dir).expanduser().resolve()
    else:
        target = (Path.home() / "Downloads" / "YtShareDownloader").resolve()
    target.mkdir(parents=True, exist_ok=True)
    return target


def _download_sync(req: JobRequest) -> DownloadResult:
    target = _safe_dir(req.destinationDirectory)
    base_opts = {
        "noplaylist": True,
        "outtmpl": str(target / "%(title).180B.%(ext)s"),
    }

    if req.format == "mp3":
        opts = {
            **base_opts,
            "format": "bestaudio/best",
            "postprocessors": [
                {
                    "key": "FFmpegExtractAudio",
                    "preferredcodec": "mp3",
                    "preferredquality": "192",
                }
            ],
        }
    else:
        opts = {**base_opts, "format": "bestvideo+bestaudio/best"}

    with YoutubeDL(opts) as ydl:
        info = ydl.extract_info(str(req.url), download=True)
        if info is None:
            raise RuntimeError("Не удалось получить данные видео.")
        if "requested_downloads" in info and info["requested_downloads"]:
            path = info["requested_downloads"][0].get("filepath")
            size = info["requested_downloads"][0].get("filesize")
        else:
            path = ydl.prepare_filename(info)
            size = info.get("filesize")
        return DownloadResult(
            title=info.get("title"),
            size_bytes=size,
            file_path=path,
        )


@app.get("/health")
def health() -> dict[str, str]:
    return {"status": "ok"}


@app.post("/jobs", response_model=JobResponse)
def create_job(req: JobRequest) -> JobResponse:
    try:
        result = _download_sync(req)
        return JobResponse(
            status="completed",
            title=result.title,
            sizeBytes=result.size_bytes,
            filePath=result.file_path,
        )
    except Exception as exc:
        raise HTTPException(
            status_code=500,
            detail=f"Ошибка загрузки: {exc}",
        ) from exc

