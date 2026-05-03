# Python backend for yt-dlp

Этот сервис принимает ссылку от Flutter-приложения и скачивает YouTube в MP3 или видео.

## Установка

```bash
cd python_backend
python -m venv .venv
.venv\Scripts\activate
pip install -r requirements.txt
```

Нужен `ffmpeg` в `PATH` для режима MP3.

## Запуск

```bash
uvicorn app:app --host 0.0.0.0 --port 8080
```

## Проверка

- `GET /health`
- `POST /jobs`

Пример тела:

```json
{
  "url": "https://www.youtube.com/watch?v=dQw4w9WgXcQ",
  "format": "mp3",
  "background": true,
  "destinationDirectory": "C:/Users/maxco/Downloads"
}
```
