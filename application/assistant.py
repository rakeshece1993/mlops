import os
import requests
from datetime import datetime
from fastapi import FastAPI,Body,HTTPException
from validator import AnswerRequest

cdn = FastAPI()
SERVICE_NAME = os.path.splitext(os.path.basename(__file__))[0]
CATALOG_URL = os.getenv("CATALOG_URL", "http://127.0.0.1:8002")
LLM_URL=os.getenv("LLM_URL", "http://127.0.0.1:11434")
LLM_MODEL = os.getenv("LLM_MODEL", "qwen2.5:0.5b")

@cdn.get('/healthz')
def app_health():
    return {
        "service": SERVICE_NAME,
        "status": "Running",
        "time": datetime.now().strftime("%Y-%m-%d %H:%M:%S"),
    }



@cdn.post("/answer")
def get_answer(req: AnswerRequest):
    context = ""
    if req.item_id is not None:
        try:
            r = requests.get(f"{CATALOG_URL}/items/{req.item_id}", timeout=5)
        except requests.RequestException:
            raise HTTPException(status_code=502, detail="Catalog service unreachable")
        if r.status_code == 404:
            raise HTTPException(status_code=404, detail=f"Item {req.item_id} not found")
        context = f"Item details: {r.json()}\n"

    messages = [
        {"role": "system", "content": "Answer using only the item details given. If the answer isn't there, say you don't know."},
        {"role": "user", "content": f"{context}Question: {req.question}"},
    ]
    try:
        resp = requests.post(
            f"{LLM_URL}/api/chat",
            json={"model": LLM_MODEL, "stream": False, "messages": messages},
            timeout=60,
        )
        resp.raise_for_status()
    except requests.RequestException:
        raise HTTPException(status_code=502, detail="LLM service unreachable")
    return {"answer": resp.json()["message"]["content"]}



    
