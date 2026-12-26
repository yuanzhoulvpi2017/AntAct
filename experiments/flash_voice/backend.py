"""Local and SSH JSON-lines entry point for AntAct."""

import asyncio
import json
import logging
import os
import sys
from pathlib import Path

if __name__ == "__main__" and sys.flags.isolated:
    sys.path.insert(0, str(Path(__file__).resolve().parent))
from agent.conversation import Conversation, emit
from agent.models import local_models, make_model


async def serve():
    if sys.argv[1:] == ["--local"]:
        config = json.loads(sys.stdin.buffer.readline(8192))
        model, child, vision = local_models(config)
        del config
    else:
        model = make_model(provider=os.getenv("ANTACT_PROVIDER", "deepseek"), model_id=os.getenv("ANTACT_MODEL"))
        child = vision = model
    session = Conversation(model, child_model=child, vision_model=vision)
    consumer = asyncio.create_task(session.consume())
    emit({"ready": True, "agentSettings": 1, "provider": session.provider, "model": model.model,
          "childModel": child.model, "visionModel": vision.model if session.vision else None})
    try:
        while raw := await asyncio.to_thread(sys.stdin.buffer.readline):
            await session.submit(json.loads(raw))
    finally:
        consumer.cancel()
        await asyncio.gather(consumer, return_exceptions=True)
        await session.interrupt()
        clients = {id(m.client): m.client for m in (model, child, vision)}
        await asyncio.gather(*(client.close() for client in clients.values()))


if __name__ == "__main__":
    logging.disable(logging.CRITICAL)
    asyncio.run(serve())
