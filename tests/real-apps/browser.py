#!/usr/bin/env python3
"""Exercise a visible Chromium window on nested LAME with Chrome DevTools MCP."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import select
import shutil
import signal
import subprocess
import time

from session import CLIENT_ERROR, ensure_running, private_session, read_trace, require, stop, wait_for


class DevTools:
  """Newline-delimited MCP JSON-RPC on the server's private stdio pipes."""

  def __init__(self, process):
    self.process = process
    self.sequence = 0
    self.pending = b""

  def send(self, message):
    self.process.stdin.write(json.dumps(dict(jsonrpc="2.0", **message)).encode() + b"\n")
    self.process.stdin.flush()

  def request(self, method, params):
    self.sequence += 1
    self.send(dict(id=self.sequence, method=method, params=params))
    deadline = time.monotonic() + 30
    while True:
      while b"\n" not in self.pending:
        remaining = deadline - time.monotonic()
        if remaining <= 0 or not select.select([self.process.stdout], [], [], remaining)[0]:
          raise RuntimeError(f"MCP timed out during {method}")
        chunk = os.read(self.process.stdout.fileno(), 65536)
        require(chunk, f"MCP closed the connection during {method}")
        self.pending += chunk
      line, self.pending = self.pending.split(b"\n", 1)
      reply = json.loads(line)
      if reply.get("id") == self.sequence:
        require("result" in reply, f"MCP {method} failed: {reply}")
        return reply["result"]

  def tool(self, name, **arguments):
    result = self.request("tools/call", dict(name=name, arguments=arguments))
    require(not result.get("isError"), f"MCP {name} failed: {result}")
    return result

  def call(self, name, page_id, **arguments):
    result = self.tool(name, pageId=page_id, **arguments)
    return "\n".join(item["text"] for item in result["content"] if item["type"] == "text")


def check(session, browser, server):
  profile = session.runtime / "chromium-profile"
  page = session.runtime / "fixture.html"
  page.write_text("""<!doctype html>
<title>LAME browser test</title>
<label>Message <input autofocus></label>
<button>Apply</button>
<p><output></output></p>
<script>
  document.querySelector('button').onclick = () => {
    const message = document.querySelector('input').value;
    document.title = message;
    document.querySelector('output').textContent = message;
    document.body.style.backgroundColor = '#c9e6db';
  };
</script>
""", encoding="utf-8")
  process = session.start([
    browser, "--ozone-platform=wayland", f"--user-data-dir={profile}", "--remote-debugging-port=0",
    "--no-first-run", "--no-default-browser-check", "--disable-background-networking",
    "--disable-component-update", "--disable-sync", "--password-store=basic", page.as_uri(),
  ], name="chromium")
  log = session.logs / "chromium.log"

  def debugging_port():
    ensure_running(process, log)
    port_file = profile / "DevToolsActivePort"
    if port_file.exists():
      lines = port_file.read_text().splitlines()
      if lines and lines[0].isdigit():
        return int(lines[0])

  port = wait_for(debugging_port, "private Chromium debugging endpoint", 20)
  bridge = session.start([server, f"--browserUrl=http://127.0.0.1:{port}", "--no-usage-statistics",
                          "--no-performance-crux"], name="devtools", stdin=subprocess.PIPE, capture=True)
  mcp = DevTools(bridge)
  version = mcp.request("initialize", dict(protocolVersion="2025-03-26", capabilities={},
                       clientInfo=dict(name="lame-browser-test", version="1")))["serverInfo"]
  mcp.send(dict(method="notifications/initialized"))
  pages = mcp.tool("list_pages")["content"]
  lines = [line for item in pages if item["type"] == "text" for line in item["text"].splitlines()]
  targets = [re.match(r"^(\d+): ", line) for line in lines if page.as_uri() in line]
  require(len(targets) == 1 and targets[0], f"Could not identify the private fixture in {lines}")
  page_id = int(targets[0][1])
  snapshot = mcp.call("take_snapshot", page_id)
  field = re.search(r'uid=([\w-]+) textbox "Message', snapshot)
  button = re.search(r'uid=([\w-]+) button "Apply"', snapshot)
  require(field and button, f"Could not identify controls: {snapshot}")
  mcp.call("fill", page_id, uid=field[1], value="LAME browser edit")
  mcp.call("click", page_id, uid=button[1])
  result = mcp.call("evaluate_script", page_id,
                    function="() => [document.title, document.querySelector('output').textContent]")
  require(result.count('"LAME browser edit"') == 2, f"Browser edit check failed: {result}")
  # Chromium can defer native repaint while this DevTools client is attached.
  stop(bridge)

  def titled_frame():
    ensure_running(process, log)
    trace = read_trace(log)
    require(not re.search(CLIENT_ERROR, trace), "Chromium reported a Wayland protocol error")
    title = re.search(r'xdg_toplevel[#@](\d+)\.set_title\("LAME browser edit', trace)
    if not title:
      return
    role = re.search(rf'xdg_surface[#@](\d+)\.get_toplevel\(new id xdg_toplevel[#@]{title[1]}\)', trace)
    surface = role and re.search(rf'get_xdg_surface\(new id xdg_surface[#@]{role[1]}, wl_surface[#@](\d+)\)', trace)
    if not surface:
      return
    requests = rf'wl_surface[#@]{surface[1]}'
    after_edit = trace[title.end():]
    attach = re.search(rf'{requests}\.attach\(wl_buffer[#@](\d+),', after_edit)
    if attach and re.search(rf'{requests}\.commit\(\)', after_edit[attach.end():]):
      return dict(toplevel=int(title[1]), surface=int(surface[1]), buffer=int(attach[1]))

  mapped = wait_for(titled_frame, "a committed Chromium buffer with the edited title", 15)
  return dict(mcp=version, window=mapped, title="LAME browser edit")


def main():
  parser = argparse.ArgumentParser(description=__doc__)
  parser.add_argument("--nested", type=Path, required=True)
  parser.add_argument("--browser", required=True, help="Chromium executable")
  parser.add_argument("--mcp", required=True, help="chrome-devtools-mcp executable")
  parser.add_argument("--logs", type=Path, required=True)
  args = parser.parse_args()
  browser, server = shutil.which(args.browser), shutil.which(args.mcp)
  if not browser or not server:
    parser.error("Both the Chromium and Chrome DevTools MCP executables must be available")
  nested = args.nested.resolve()
  if not nested.is_file() or not os.access(nested, os.X_OK):
    parser.error(f"nested compositor must be executable: {nested}")
  args.logs.mkdir(mode=0o700, parents=True, exist_ok=False)
  report = dict(nested_sha256=hashlib.sha256(nested.read_bytes()).hexdigest(),
                browser=subprocess.check_output([browser, "--version"], text=True, timeout=5).strip())

  def interrupt(*_):
    raise KeyboardInterrupt
  for sig in (signal.SIGTERM, signal.SIGHUP):
    signal.signal(sig, interrupt)
  try:
    with private_session(args.logs, nested) as session:
      report.update(check(session, browser, server))
    report["status"] = "passed"
    print("PASS Chromium browser edit")
  except (Exception, KeyboardInterrupt) as error:
    report.update(status="failed", error=str(error))
    raise
  finally:
    (args.logs / "checkpoints.json").write_text(json.dumps(report, indent=2) + "\n")


if __name__ == "__main__":
  main()
