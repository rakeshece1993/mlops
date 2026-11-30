from pydantic import BaseModel
from typing import Optional

class AnswerRequest(BaseModel):
    question: str
    item_id: Optional[int] = None