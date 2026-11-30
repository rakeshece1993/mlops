import os
import requests
from datetime import datetime
from fastapi import FastAPI, HTTPException
from validator import AnswerRequest


cdn = FastAPI()
SERVICE_NAME = os.path.splitext(os.path.basename(__file__))[0]
CATALOG_URL = os.getenv("CATALOG_URL", "http://localhost:8002")
ASSISTANT_URL = os.getenv("ASSISTANT_URL", "http://localhost:8003")

print(f"""
Gateway service will connect to 
{CATALOG_URL}
{ASSISTANT_URL}
""")

@cdn.get("/healthz")
def health():
    return {"service": SERVICE_NAME,
            "status": "Running",
            "time": datetime.now().strftime("%Y-%m-%d %H:%M:%S"),}

@cdn.get("/api/v1/items")
def list_items():
    try:
        resp = requests.get(f"{CATALOG_URL}/items", timeout=5)
    except requests.RequestException:
        raise HTTPException(status_code=502, detail="Catalog service unreachable")
    return resp.json()

@cdn.post("/api/v1/ask")
def get_answer(req: AnswerRequest):
    try:
        resp = requests.post(
            f"{ASSISTANT_URL}/answer",
            json=req.model_dump(),
            timeout=90,
        )
    except requests.RequestException:
        raise HTTPException(status_code=502, detail="Assistant service unreachable")
    if resp.status_code != 200:
        raise HTTPException(status_code=resp.status_code,
                            detail=resp.json().get("detail", "Assistant error"))
    return resp.json()

