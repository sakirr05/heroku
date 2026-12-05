"""demo-api - a tiny FastAPI service, to exercise the python buildpack.

Two things here are deliberate and both are twelve-factor rules:

  * the port comes from the environment ($PORT), never hardcoded. The
    platform decides where the app listens.
  * config comes from the environment too, so the same build runs in any
    environment without being rebuilt.
"""

import os
import socket

from fastapi import FastAPI

app = FastAPI(title="demo-api")


@app.get("/")
def root():
    return {
        "app": os.environ.get("HEROKY_APP", "unknown"),
        "greeting": os.environ.get("GREETING", "hello from heroky"),
        "host": socket.gethostname(),
        "pid": os.getpid(),
        # Set by config:set, so you can see a config change take effect.
        "release_note": os.environ.get("RELEASE_NOTE", "none"),
    }


@app.get("/health")
def health():
    """What doctor's HTTP check and nginx's upstream check both hit."""
    return {"status": "ok"}
