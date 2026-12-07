# Scripted OpenAI-compatible chat-completions endpoint for scripts/e2e/run.sh.
# Non-streaming only (ARTEX_LLM_STREAM=false). Every request is logged to
# /log/requests.jsonl. The goal decomposer gets one set_goals call; any agent that
# offers Bash gets one Bash call running PROBE; once a tool result carries MARK the
# answer is final; everything else gets a short plain answer.
import json, time, sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
MARK = "E2E-PROBE-DONE"
PROBE = (
  "for t in nuclei httpx subfinder katana ffuf dalfox sqlmap bbot hydra hashcat nmap node playwright-cli playwright-mcp; "
  "do printf 'which %s=%s\\n' \"$t\" \"$(command -v $t || echo MISSING)\"; done; "
  "echo '--- versions'; "
  "nuclei -version -duc 2>&1 | grep -i 'engine version'; httpx -version 2>&1 | tail -1; ffuf -V 2>&1 | tail -1; sqlmap --version 2>&1 | tail -1; "
  "python3 -c 'import requests, bs4, lxml, yaml, jinja2; print(\"python-libs OK\")' 2>&1 | tail -1; "
  "echo \"id=$(id -u):$(id -g) host=$(hostname)\"; echo " + MARK + "; true"
)
def log(obj):
    with open("/log/requests.jsonl", "a") as f: f.write(json.dumps(obj) + "\n")
class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("content-length", 0))) or b"{}")
        msgs = body.get("messages", [])
        tools = [t.get("function", {}).get("name") for t in body.get("tools", []) or []]
        done = any(m.get("role") == "tool" and MARK in json.dumps(m.get("content")) for m in msgs)
        n = int(time.time() * 1000)
        if done:
            msg = {"role": "assistant", "content": "Probe finished. " + MARK}
            kind = "final"
        elif "set_goals" in tools and not any(m.get("role") == "tool" for m in msgs):
            msg = {"role": "assistant", "content": None, "tool_calls": [{"id": f"call_{n}", "type": "function",
                   "function": {"name": "set_goals", "arguments": json.dumps({"goals": [{"text": "The tooling probe command runs once in the task sandbox and its output is returned verbatim."}]})}}]}
            kind = "set_goals"
        elif "Bash" in tools:
            msg = {"role": "assistant", "content": None, "tool_calls": [{"id": f"call_{n}", "type": "function",
                   "function": {"name": "Bash", "arguments": json.dumps({"command": PROBE})}}]}
            kind = "bash"
        else:
            msg = {"role": "assistant", "content": "Acknowledged."}
            kind = "plain"
        log({"t": n, "path": self.path, "kind": kind, "tools": tools, "n_msgs": len(msgs),
             "last_role": msgs[-1].get("role") if msgs else None,
             "tool_results": [m.get("content") for m in msgs if m.get("role") == "tool"]})
        out = {"id": f"chatcmpl-{n}", "object": "chat.completion", "created": n // 1000, "model": body.get("model", "mock"),
               "choices": [{"index": 0, "message": msg, "finish_reason": "tool_calls" if kind in ("bash", "set_goals") else "stop"}],
               "usage": {"prompt_tokens": 10, "completion_tokens": 10, "total_tokens": 20}}
        data = json.dumps(out).encode()
        self.send_response(200); self.send_header("content-type", "application/json"); self.send_header("content-length", str(len(data))); self.end_headers(); self.wfile.write(data)
    def do_GET(self):
        data = json.dumps({"object": "list", "data": [{"id": "mock", "object": "model"}]}).encode()
        self.send_response(200); self.send_header("content-type", "application/json"); self.send_header("content-length", str(len(data))); self.end_headers(); self.wfile.write(data)
ThreadingHTTPServer(("0.0.0.0", 8080), H).serve_forever()
