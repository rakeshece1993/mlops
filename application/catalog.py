import os
from datetime import datetime
from fastapi import FastAPI, HTTPException

cdn = FastAPI()

SERVICE_NAME = os.path.splitext(os.path.basename(__file__))[0] 

item_list = [
    {"id": 1, "name": "Laptop",     "price": 999.99, "in_stock": True},
    {"id": 2, "name": "Keyboard",   "price": 49.50,  "in_stock": True},
    {"id": 3, "name": "Monitor",    "price": 189.00, "in_stock": False},
    {"id": 4, "name": "USB Cable",  "price": 9.99,   "in_stock": True},
    {"id": 5, "name": "Headphones", "price": 79.00,  "in_stock": False},
]

def find_item(_id):
      for each_item in item_list:
             if each_item['id'] == _id:
                    return each_item



@cdn.get('/healthz')
def app_health():
    return {
        "service": SERVICE_NAME,
        "status": "Running",
        "time": datetime.now().strftime("%Y-%m-%d %H:%M:%S"),
    }

@cdn.get("/items",status_code=200)
def get_items():
       return item_list

@cdn.get("/items/{_id}",status_code=200)
def get_item(_id:int):
       item = find_item(_id)
       if item:
           return item
       else: 
            raise HTTPException(status_code=404,detail=f"Item id of {_id} not found")

    
      

    