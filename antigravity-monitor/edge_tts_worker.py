#!/usr/bin/env python3
"""Persistent JSON-lines TTS worker for Antigravity Monitor using Microsoft Edge Neural TTS."""

import asyncio
import json
import os
import sys
import edge_tts

DEFAULT_VOICE = "zh-CN-YunxiNeural"
DEFAULT_RATE = "+75%"
DEFAULT_VOLUME = "+50%"
MAX_CONCURRENCY = 2


async def synth_chunk(text: str, voice: str, rate: str, volume: str, out_path: str) -> tuple[bool, str | None]:
    os.makedirs(os.path.dirname(out_path), exist_ok=True)
    tmp_path = out_path + ".part"
    last_err = None

    for attempt in range(2):
        try:
            communicate = edge_tts.Communicate(text=text, voice=voice, rate=rate, volume=volume)
            await communicate.save(tmp_path)
            if os.path.exists(tmp_path) and os.path.getsize(tmp_path) > 0:
                os.replace(tmp_path, out_path)
                return True, None
            last_err = "empty audio output"
        except asyncio.CancelledError:
            if os.path.exists(tmp_path):
                try:
                    os.remove(tmp_path)
                except OSError:
                    pass
            raise
        except Exception as exc:
            last_err = str(exc)
            if os.path.exists(tmp_path):
                try:
                    os.remove(tmp_path)
                except OSError:
                    pass
            if attempt == 0:
                await asyncio.sleep(0.25)

    return False, last_err or "synthesis failed"


async def main():
    sem = asyncio.Semaphore(MAX_CONCURRENCY)
    write_lock = asyncio.Lock()

    async def send(payload: dict):
        line = json.dumps(payload, ensure_ascii=False) + "\n"
        async with write_lock:
            sys.stdout.write(line)
            sys.stdout.flush()

    async def handle_request(req: dict):
        req_id = req.get("id")
        gen = req.get("gen")
        index = req.get("index")
        text = (req.get("text") or "").strip()
        voice = req.get("voice") or DEFAULT_VOICE
        rate = req.get("rate") or DEFAULT_RATE
        volume = req.get("volume") or DEFAULT_VOLUME
        out_path = req.get("out")

        if not text or not out_path:
            await send({
                "id": req_id,
                "gen": gen,
                "index": index,
                "ok": False,
                "error": "empty text or output path",
            })
            return

        async with sem:
            ok, err = await synth_chunk(text, voice, rate, volume, out_path)

        await send({
            "id": req_id,
            "gen": gen,
            "index": index,
            "ok": ok,
            "out": out_path if ok else None,
            "error": err,
        })

    loop = asyncio.get_running_loop()
    tasks = set()

    await send({"type": "ready"})

    while True:
        raw = await loop.run_in_executor(None, sys.stdin.readline)
        if not raw:
            break
        raw = raw.strip()
        if not raw:
            continue
        try:
            req = json.loads(raw)
        except Exception:
            continue
        if req.get("type") == "quit":
            break
        task = asyncio.create_task(handle_request(req))
        tasks.add(task)
        task.add_done_callback(tasks.discard)

    for task in list(tasks):
        task.cancel()
    if tasks:
        await asyncio.gather(*tasks, return_exceptions=True)


if __name__ == "__main__":
    try:
        asyncio.run(main())
    except KeyboardInterrupt:
        pass
