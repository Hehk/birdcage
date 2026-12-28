import argparse
from contextlib import closing
from http.client import HTTPConnection
import json
from pathlib import Path
import secrets
import shutil
import socket
import sqlite3
import subprocess
import sys
import tempfile
import time


HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
BASE_ID = 9007199254740992


def seed(db):
    def event(offset, tag, **payload):
        db.execute(
            "INSERT INTO events(event_id, created_at, version, data) VALUES (?, ?, 1, ?)",
            (BASE_ID + offset, "2026-01-01T00:00:00Z", json.dumps({
                "kind": tag, "payload": {"session_id": "router", **payload},
            })),
        )

    event(1, "SessionCreated", kind="Router", title={"Some": "Router"})
    event(2, "UserReceived", content="seed")
    event(3, "TurnStarted", input_id=BASE_ID + 2)
    turn = {"turn_id": BASE_ID + 3}
    event(4, "AssistantMessage", **turn, parent_id=BASE_ID + 2, content="ready 📚", phase="FinalAnswer")
    # The server defaults to 50 rows; the entire second page is internal.
    for offset in range(5, 101):
        event(offset, "ReasoningReceived", **turn, parent_id=BASE_ID + offset - 1, content="internal")
    event(101, "TurnSucceeded", **turn, parent_id=BASE_ID + 100, input_id=BASE_ID + 2)
    event(102, "SessionRenamed", title="None")
    event(103, "SessionCreated", session_id="00000000-0000-4000-8000-000000000001",
          kind="Worker", title="None")


def wait_ready(server, port, token):
    deadline = time.monotonic() + 8
    while time.monotonic() < deadline and server.poll() is None:
        with closing(HTTPConnection("127.0.0.1", port, timeout=0.5)) as connection:
            try:
                connection.request("GET", "/events", headers={"Authorization": f"Bearer {token}"})
                with connection.getresponse() as response:
                    if response.status == 200:
                        return
            except OSError:
                pass
        time.sleep(0.05)
    raise RuntimeError("live server did not become ready")


def build_consumer(bundle, work):
    vendor = work / "vendor/events"
    vendor.mkdir(parents=True)
    subprocess.run(["tar", "--zstd", "-xf", bundle, "-C", vendor], check=True, timeout=15)
    shutil.copyfile(HERE / "main.roc", work / "main.roc")
    subprocess.run([ROOT / ".tools/roc/roc", "build", "--opt=dev", "--output=consumer", "main.roc"],
                   cwd=work, check=True, timeout=120)


def live(server, work, ip):
    if [name for _, name in socket.if_nameindex()] != ["lo"]:
        raise RuntimeError("live sync requires a loopback-only network namespace")
    home = {"HOME": str(work / "home"), "TMPDIR": str(work)}
    (work / "home").mkdir()
    subprocess.run([ip, "link", "set", "lo", "up"], env=home, check=True, timeout=5)

    token = secrets.token_hex(16)
    env = dict(home, XDG_STATE_HOME=str(work / "state"), BIRDCAGE_API_TOKEN=token,
               OPENAI_API_KEY="invalid-local-test")
    db_path = work / "state/birdcage/sessions/sessions.sqlite3"
    subprocess.run([server, "migrate", "up"], env=env, cwd=work, check=True, timeout=15)
    with closing(sqlite3.connect(db_path)) as db, db:
        seed(db)
    subprocess.run([server, "rebuild"], env=env, cwd=work, check=True, timeout=15)

    with socket.socket() as reservation:
        reservation.bind(("127.0.0.1", 0))
        port = reservation.getsockname()[1]
    addr = f"127.0.0.1:{port}"
    env["BIRDCAGE_LISTEN"] = addr
    log_path = work / "server.log"
    with log_path.open("w") as log, subprocess.Popen([server], env=env, cwd=work, stdout=log, stderr=log) as process:
        try:
            wait_ready(process, port, token)
            subprocess.run([work / "consumer"], input=f"http://{addr}\n{token}\n", text=True,
                           cwd=work, env=home, check=True, timeout=20)
        except Exception:
            print(log_path.read_text())
            raise
        finally:
            process.terminate()
            try:
                process.wait(timeout=3)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait(timeout=3)


def main():
    parser = argparse.ArgumentParser(description="Run the public Roc sync consumer against the local Birdcage server.")
    parser.add_argument("bundle", type=Path, help="trusted bundle from `just client`")
    parser.add_argument("--server", type=Path, default=ROOT / "build/birdcage-server")
    args = parser.parse_args()
    # Prefer the distro binary so an AppArmor profile for /usr/bin/unshare can apply.
    unshare = "/usr/bin/unshare" if Path("/usr/bin/unshare").is_file() else shutil.which("unshare")
    ip = shutil.which("ip")
    if not unshare or not ip:
        parser.error("live sync requires util-linux unshare and iproute2")
    with tempfile.TemporaryDirectory(prefix="birdcage-live-") as temp:
        work = Path(temp)
        build_consumer(args.bundle.resolve(), work)
        # Killing the namespace init on timeout also kills the server.
        subprocess.run([unshare, "--user", "--map-root-user", "--net", "--pid", "--kill-child", "--",
                        sys.executable, "-I", __file__, "--isolated", args.server.resolve(), work, Path(ip).resolve()],
                       cwd=work, env={}, check=True, timeout=70)


if __name__ == "__main__":
    if sys.argv[1:2] == ["--isolated"]:
        server_path, work_path, ip_path = sys.argv[2:]
        live(Path(server_path), Path(work_path), ip_path)
    else:
        main()
