#!/usr/bin/env python3
"""Prototype of the on-device init agent, driven from the laptop over adb.

Runs llm-a64 --chat -S agent/system.txt on the phone (recovery with adb),
sends agent/init.txt, executes the model's <tool_call>s on the phone and
returns <tool_response>s, the way /init will on the device. For prompt work.

    tools/agent-proto.py [max_steps]
"""
import json, os, re, subprocess, sys

HERE = os.path.dirname(os.path.abspath(__file__)) + "/.."
DIR = "/data/local/tmp/llmasm"
MAX_STEPS = int(sys.argv[1]) if len(sys.argv) > 1 else 10
# the one hard limit: battery, charging and thermal protection (fire risk)
GUARD = ("power_supply", "thermal", "msm_thermal", "/charger", "battery")

def sh(cmd):
    return subprocess.run(["adb", "shell", cmd], capture_output=True, text=True).stdout

def run_tool(name, args):
    path = str(args.get("path", ""))
    if name in ("list_dir", "read_file"):
        # forgiving: a directory is listed, a file is read, whichever tool was used
        out = sh(f"if [ -d '{path}' ]; then ls '{path}'; else head -c 800 '{path}'; fi 2>&1")
        return out.strip() if not out.strip().count("\n") < 0 else out
    if name == "write_file":
        if any(g in path for g in GUARD):
            return "refused: battery, charging and thermal protection are not writable"
        return sh(f"echo '{args.get('value','')}' > '{path}' 2>&1 && echo ok").strip()
    return f"unknown tool {name}"

subprocess.run(["adb", "push", f"{HERE}/agent/system.txt", f"{DIR}/system.txt"], capture_output=True)
p = subprocess.Popen(["adb", "shell", f"cd {DIR} && ./llm-a64 -m qwen3-0.6b-q8_0.asmbin --chat -S system.txt -n 200 -t 4 -c 4096 2>/dev/null"],
                     stdin=subprocess.PIPE, stdout=subprocess.PIPE)

def ask(text):
    line = text.replace("\\", "\\\\").replace("\n", "\\n")
    p.stdin.write(line.encode() + b"\n"); p.stdin.flush()
    out = b""
    while not out.endswith(b"\x1e"):
        c = p.stdout.read(1)
        if not c: break
        out += c
    out = out[:-1].decode("utf-8", "replace").replace("\r", "")
    # the recovery's adbd only offers a pty, which echoes our line back
    if out.startswith(line):
        out = out[len(line):]
    return out.strip()

msg = open(f"{HERE}/agent/init.txt").read().strip()
for step in range(MAX_STEPS):
    ans = ask(msg)
    print(f"--- step {step}\n[model] {ans}", flush=True)
    calls = re.findall(r"<tool_call>\s*(\{.*?\})\s*</tool_call>", ans, re.S)
    if not calls:
        break
    resp = []
    for c in calls:
        try:
            j = json.loads(c); out = run_tool(j.get("name"), j.get("arguments", {}))
        except Exception as e:
            out = f"invalid tool call: {e}"
        print(f"[tool] {out[:300]}", flush=True)
        resp.append(f"<tool_response>\n{out}\n</tool_response>")
    msg = "\n".join(resp)
p.stdin.close(); p.wait()
