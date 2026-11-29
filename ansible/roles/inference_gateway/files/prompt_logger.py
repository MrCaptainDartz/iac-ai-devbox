"""Opt-in prompt audit trail: one JSON line per model call, on the gateway's journal."""

import json
import os
import threading
from datetime import datetime, timezone

from litellm.integrations.custom_logger import CustomLogger

# Below journald's LineMax (48K by default), counted in bytes: a longer line would be split.
MAX_LINE = 32000
_LOCK = threading.Lock()


def _write(prefix, payload):
    blob = (prefix + payload + "\n").encode("utf-8", "replace")
    with _LOCK:
        view = memoryview(blob)
        while view:
            view = view[os.write(2, view):]


def _field(value, name):
    if value is None:
        return None
    if isinstance(value, dict):
        return value.get(name)
    return getattr(value, name, None)


def _message(response_obj):
    choices = _field(response_obj, "choices") or []
    out = []
    for choice in choices:
        message = _field(choice, "message")
        if message is None:
            continue
        out.append({
            "content": _field(message, "content"),
            "tool_calls": _field(message, "tool_calls"),
        })
    return out or None


def _usage(response_obj):
    usage = _field(response_obj, "usage")
    return dict(usage) if usage else None


def _embeddings(response_obj):
    data = _field(response_obj, "data")
    return f"{len(data)} embedding(s)" if data else None


class PromptLogger(CustomLogger):
    def _emit(self, kwargs, response_obj, status):
        litellm_params = kwargs.get("litellm_params") or {}
        metadata = litellm_params.get("metadata") or kwargs.get("metadata") or {}
        if response_obj is None:
            response_obj = kwargs.get("complete_response")
        line = {
            "ts": datetime.now(timezone.utc).isoformat(timespec="milliseconds"),
            "event": "llm-call",
            "status": status,
            "alias": metadata.get("model_group") or kwargs.get("model"),
            "model": kwargs.get("model"),
            "call_id": kwargs.get("litellm_call_id"),
            "messages": kwargs.get("messages"),
            "response": _message(response_obj) or _embeddings(response_obj),
            "usage": _usage(response_obj),
        }
        if status == "failure":
            error = kwargs.get("exception") or kwargs.get("traceback_exception") or response_obj
            line["error"] = str(error)[:2000]
        payload = json.dumps(line, ensure_ascii=False, default=str)
        if len(("AUDIT " + payload).encode("utf-8", "replace")) > MAX_LINE:
            line["messages"] = f"<truncated, {len(payload)} chars serialized>"
            line["response"] = "<truncated>"
            payload = json.dumps(line, ensure_ascii=False, default=str)
        _write("AUDIT ", payload)

    def log_success_event(self, kwargs, response_obj, start_time, end_time):
        self._emit(kwargs, response_obj, "success")

    def log_failure_event(self, kwargs, response_obj, start_time, end_time):
        self._emit(kwargs, response_obj, "failure")

    async def async_log_success_event(self, kwargs, response_obj, start_time, end_time):
        self._emit(kwargs, response_obj, "success")

    async def async_log_failure_event(self, kwargs, response_obj, start_time, end_time):
        self._emit(kwargs, response_obj, "failure")


prompt_logger = PromptLogger()
