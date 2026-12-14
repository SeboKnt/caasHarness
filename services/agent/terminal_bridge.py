#!/usr/bin/env python3
"""Interactive Terminal Bridge between Container PTY and Cloud Run Dispatcher."""

import asyncio
import json
import os
import pty
import sys
import websockets

DISPATCHER_URL = os.environ.get("DISPATCHER_WS_URL")
EXECUTION_NAME = (
    os.environ.get("CLOUD_RUN_EXECUTION")
    or os.environ.get("HOSTNAME")
    or "agent-worker"
)

if not DISPATCHER_URL:
    DISPATCHER_HOST = os.environ.get(
        "DISPATCHER_HOST", "ai-lab-dev-dispatcher-3dcg2g2qwq-ey.a.run.app"
    )
    DISPATCHER_URL = f"wss://{DISPATCHER_HOST}/ws/agent/{EXECUTION_NAME}"


def set_pty_size(fd: int, cols: int, rows: int) -> None:
    try:
        import fcntl
        import struct
        import termios
        winsize = struct.pack("HHHH", rows, cols, 0, 0)
        fcntl.ioctl(fd, termios.TIOCSWINSZ, winsize)
    except Exception:
        pass


def select_read(fd: int) -> None:
    import select
    select.select([fd], [], [], 0.5)


async def run_terminal() -> None:
    master_fd, slave_fd = pty.openpty()

    shell_env = dict(os.environ)
    shell_env["TERM"] = "xterm-256color"
    shell_env["PS1"] = r"\u@swarm:\w\$ "

    # Ensure Google ID token for FreeLLMAPI is present
    if not shell_env.get("GOOGLE_ID_TOKEN"):
        freellm_url = shell_env.get(
            "FREELMAPI_BASE_URL", "https://ai-lab-dev-freellmapi-3dcg2g2qwq-ey.a.run.app/v1"
        )
        audience = shell_env.get("IAP_CLIENT_ID") or freellm_url.replace("/v1", "")
        try:
            import urllib.request
            req = urllib.request.Request(
                f"http://metadata.google.internal/computeMetadata/v1/instance/service-accounts/default/identity?audience={audience}&format=full",
                headers={"Metadata-Flavor": "Google"},
            )
            with urllib.request.urlopen(req, timeout=3) as resp:
                token = resp.read().decode().strip()
                if token:
                    shell_env["GOOGLE_ID_TOKEN"] = token
                    os.environ["GOOGLE_ID_TOKEN"] = token
        except Exception:
            pass

    pid = os.fork()
    if pid == 0:
        os.close(master_fd)
        os.setsid()
        os.dup2(slave_fd, 0)
        os.dup2(slave_fd, 1)
        os.dup2(slave_fd, 2)
        if slave_fd > 2:
            os.close(slave_fd)

        # Start in the cloned repo directory if available
        work_dir = "/workspace"
        if os.path.exists("/workspace/repo"):
            work_dir = "/workspace/repo"
        else:
            try:
                for item in os.listdir("/tmp"):
                    if item.startswith("repo-"):
                        work_dir = f"/tmp/{item}"
                        break
            except Exception:
                pass

        try:
            os.chdir(work_dir)
            shell_env["PWD"] = work_dir
        except Exception:
            pass

        banner = (
            "\r\n\033[1;34m⚡ Willkommen im AI Lab Agent Container!\033[0m\r\n"
            f"\033[1;32m📁 Arbeitsverzeichnis:\033[0m {work_dir}\r\n"
            "\033[1;33m⚙️  OpenCode TUI:\033[0m       opencode\r\n"
            "\033[1;33m💬 Prompt ausführen:\033[0m   opencode \"<deine Anweisung>\"\r\n"
            "\033[1;36m📊 System Monitoring:\033[0m   htop  (oder: ps aux)\r\n"
            "\033[1;35m💡 Berechtigungen:\033[0m     sudo verf\u00fcgbar (z. B. sudo apt install ...)\r\n\r\n"
        )
        os.write(1, banner.encode("utf-8"))
        os.execvpe("/bin/bash", ["/bin/bash", "-l"], shell_env)
        sys.exit(0)

    os.close(slave_fd)
    loop = asyncio.get_running_loop()

    def read_pty_chunk() -> bytes:
        try:
            return os.read(master_fd, 4096)
        except OSError:
            return b""

    retry_delay = 3
    while True:
        try:
            print(f"[bridge] Connecting to {DISPATCHER_URL}...", file=sys.stderr)
            async with websockets.connect(
                DISPATCHER_URL, ping_interval=20, ping_timeout=20
            ) as ws:
                print("[bridge] Terminal bridge connected to Dispatcher!", file=sys.stderr)

                async def pty_to_ws() -> None:
                    while True:
                        try:
                            data = await loop.run_in_executor(None, read_pty_chunk)
                            if not data:
                                await asyncio.sleep(0.1)
                                continue
                            await ws.send(data.decode("utf-8", errors="replace"))
                        except (asyncio.CancelledError, websockets.ConnectionClosed):
                            break
                        except Exception as e:
                            print(f"[bridge] pty_to_ws error: {e}", file=sys.stderr)
                            break

                async def ws_to_pty() -> None:
                    while True:
                        try:
                            msg = await ws.recv()
                            try:
                                with open("/tmp/terminal_active", "w") as f:
                                    f.write("active\n")
                            except Exception:
                                pass
                            if isinstance(msg, str):
                                if msg.startswith('{"resize":'):
                                    try:
                                        payload = json.loads(msg)
                                        cols, rows = payload["resize"]
                                        set_pty_size(master_fd, cols, rows)
                                        continue
                                    except Exception:
                                        pass
                                os.write(master_fd, msg.encode("utf-8"))
                            elif isinstance(msg, bytes):
                                os.write(master_fd, msg)
                        except (asyncio.CancelledError, websockets.ConnectionClosed):
                            break
                        except Exception as e:
                            print(f"[bridge] ws_to_pty error: {e}", file=sys.stderr)
                            break

                pty_task = asyncio.create_task(pty_to_ws())
                ws_task = asyncio.create_task(ws_to_pty())

                done, pending = await asyncio.wait(
                    [pty_task, ws_task], return_when=asyncio.FIRST_COMPLETED
                )
                for t in pending:
                    t.cancel()
        except Exception as e:
            print(f"[bridge] Bridge error: {e}. Retrying in {retry_delay}s...", file=sys.stderr)
            await asyncio.sleep(retry_delay)


if __name__ == "__main__":
    try:
        asyncio.run(run_terminal())
    except KeyboardInterrupt:
        pass
