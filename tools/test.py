#!/usr/bin/env python3
"""Boot asm-os under QEMU and drive its serial shell.

  test.py IMAGE                      run the automated test suite
  test.py IMAGE --run CMD [CMD...]   boot, run the commands, print the log

Uses tools/run-qemu.sh with the serial port on stdio. A private copy of the
image is used so the suite can check the filesystem afterwards.
"""
import argparse
import os
import re
import select
import shutil
import subprocess
import sys
import time
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
PROMPT = re.compile(rb"asm-os:[^\n>]*> $")
ANSI = re.compile(rb"\x1b\[[0-9;=?]*[A-Za-z]")


class VM:
    def __init__(self, image, smp=4, mem="512M", log=None):
        env = dict(os.environ, SERIAL="stdio", SMP=str(smp), MEM=mem)
        self.p = subprocess.Popen([os.path.join(HERE, "run-qemu.sh"), image],
                                  stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                  stderr=subprocess.STDOUT, env=env)
        self.buf = b""
        self.log = log

    def _read(self, timeout):
        r, _, _ = select.select([self.p.stdout], [], [], timeout)
        if not r:
            return False
        data = os.read(self.p.stdout.fileno(), 65536)
        if not data:
            raise RuntimeError("QEMU exited")
        data = ANSI.sub(b"", data).replace(b"\r", b"")
        if self.log:
            self.log.write(data.decode(errors="replace"))
            self.log.flush()
        self.buf += data
        return True

    def expect(self, pattern, timeout=30):
        """Wait until regex `pattern` (bytes) matches; return text up to it."""
        rx = re.compile(pattern) if isinstance(pattern, bytes) else pattern
        end = time.time() + timeout
        while True:
            m = rx.search(self.buf)
            if m:
                out = self.buf[:m.end()]
                self.buf = self.buf[m.end():]
                return out.decode(errors="replace")
            left = end - time.time()
            if left <= 0:
                raise TimeoutError(f"timeout waiting for {rx.pattern!r}; got:\n"
                                   + self.buf[-2000:].decode(errors="replace"))
            self._read(min(left, 0.5))

    def send(self, text):
        # the UART has a small FIFO and no flow control: send slowly
        for ch in text.encode():
            self.p.stdin.write(bytes([ch]))
            self.p.stdin.flush()
            time.sleep(0.002)

    def cmd(self, line, timeout=30):
        self.send(line + "\r")
        out = self.expect(PROMPT, timeout)
        # drop echoed command line and trailing prompt
        out = out.split("\n", 1)[1] if "\n" in out else ""
        return PROMPT.sub(b"", out.encode()).decode()

    def boot(self, timeout=120):
        return self.expect(PROMPT, timeout)

    def close(self):
        if self.p.poll() is None:
            self.p.terminate()
            try:
                self.p.wait(5)
            except subprocess.TimeoutExpired:
                self.p.kill()


class Suite:
    def __init__(self):
        self.failed = 0
        self.passed = 0

    def check(self, name, cond, detail=""):
        if cond:
            self.passed += 1
            print(f"  PASS  {name}")
        else:
            self.failed += 1
            print(f"  FAIL  {name}")
            if detail:
                print("        " + detail.strip().replace("\n", "\n        "))


def run_suite(image, smp):
    s = Suite()
    vm = VM(image, smp=smp, log=open(os.path.join(os.path.dirname(image), "test-serial.log"), "w"))
    try:
        out = vm.boot()
        s.check("boot to shell", "asm-os ready" in out, out[-500:])
        s.check(f"{smp} CPUs online", f"smp: {smp} CPUs online" in out, out[-800:])

        out = vm.cmd("cpus")
        s.check("cpus lists all CPUs", len(re.findall(r"^\d+\s+\d+\s+\d+", out, re.M)) == smp, out)

        out = vm.cmd("smptest 8 50000", timeout=120)
        s.check("smptest counter correct", "smptest: PASS" in out, out)
        s.check("smptest ran on >1 CPU", len(re.findall(r"cpu \d+ ran", out)) > 1, out)

        out = vm.cmd("sleep 200")
        s.check("sleep returns", True)

        if "--no-fs" not in sys.argv:
            out = vm.cmd("cat /hello.txt")
            s.check("cat existing ext2 file", "Hello from asm-os on ext2!" in out, out)
            vm.cmd("mkdir /testdir")
            vm.cmd('write /testdir/a.txt "written by asm-os"')
            vm.cmd('append /testdir/a.txt " and appended"')
            out = vm.cmd("cat /testdir/a.txt")
            s.check("write + append + cat", "written by asm-os and appended" in out, out)
            # a file large enough to need indirect blocks
            out = vm.cmd("mkfile /big.bin 300000")
            out = vm.cmd("stat /big.bin")
            s.check("large file size", "300000" in out, out)
            out = vm.cmd("ls /")
            s.check("ls shows new entries", "testdir" in out and "big.bin" in out, out)
            vm.cmd('write /gone.txt "x"')
            vm.cmd("rm /gone.txt")
            out = vm.cmd("ls /")
            s.check("rm removes file", "gone.txt" not in out, out)

        if "--no-net" not in sys.argv:
            out = vm.cmd("ifconfig")
            s.check("dhcp lease", "10.0.2.15" in out, out)
            out = vm.cmd("ping 10.0.2.2", timeout=30)
            s.check("ping gateway", "bytes from 10.0.2.2" in out, out)
            out = vm.cmd("httpd")
            time.sleep(0.5)
            try:
                body = urllib.request.urlopen("http://127.0.0.1:8080/hello.txt", timeout=10).read()
                s.check("http GET over TCP", b"Hello from asm-os on ext2!" in body, repr(body))
                body = urllib.request.urlopen("http://127.0.0.1:8080/big.bin", timeout=30).read()
                s.check("http GET large file", len(body) == 300000, f"got {len(body)} bytes")
            except Exception as e:  # noqa: BLE001
                s.check("http GET over TCP", False, repr(e))
            # many concurrent connections (one kernel thread each, all CPUs)
            import concurrent.futures as cf
            def fetch(_):
                return urllib.request.urlopen("http://127.0.0.1:8080/big.bin", timeout=60).read()
            try:
                with cf.ThreadPoolExecutor(16) as ex:
                    bodies = list(ex.map(fetch, range(16)))
                s.check("16 parallel downloads", all(len(b) == 300000 for b in bodies),
                        str([len(b) for b in bodies]))
            except Exception as e:  # noqa: BLE001
                s.check("16 parallel downloads", False, repr(e))
            out = vm.cmd("tcpecho")
            time.sleep(0.3)
            try:
                import socket
                c = socket.create_connection(("127.0.0.1", 7007), timeout=10)
                payload = bytes(range(256)) * 200
                c.sendall(payload)
                got = b""
                while len(got) < len(payload):
                    chunk = c.recv(65536)
                    if not chunk:
                        break
                    got += chunk
                c.close()
                s.check("tcp echo 51200 bytes", got == payload, f"got {len(got)} bytes")
            except Exception as e:  # noqa: BLE001
                s.check("tcp echo 51200 bytes", False, repr(e))
            # active open: the OS fetches from an HTTP server on the host
            import http.server, threading
            class H(http.server.BaseHTTPRequestHandler):
                def do_GET(self):
                    body = b"hello from the host\n" * 500
                    self.send_response(200)
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
                def log_message(self, *a):
                    pass
            srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
            port = srv.server_address[1]
            threading.Thread(target=srv.serve_forever, daemon=True).start()
            out = vm.cmd(f"http 10.0.2.2 {port} /", timeout=30)
            srv.shutdown()
            s.check("tcp connect + GET from host", out.count("hello from the host") == 500,
                    out[:300] + " ... " + out[-300:])
            out = vm.cmd("netstat")

        vm.send("poweroff\r")
        try:
            vm.p.wait(15)
        except subprocess.TimeoutExpired:
            pass
    except (TimeoutError, RuntimeError) as e:
        s.check("no timeout", False, str(e))
    finally:
        vm.close()

    if "--no-fs" not in sys.argv:
        part = image + ".ext2"
        subprocess.run(["dd", f"if={image}", f"of={part}", "bs=512", "skip=67584",
                        "count=192512", "status=none"], check=True)
        r = subprocess.run(["e2fsck", "-fn", part], capture_output=True, text=True)
        s.check("e2fsck clean after run", r.returncode == 0, r.stdout + r.stderr)
        r = subprocess.run(["debugfs", "-R", "cat /testdir/a.txt", part],
                           capture_output=True, text=True)
        s.check("host reads file written by OS", "written by asm-os and appended" in r.stdout,
                r.stdout + r.stderr)
        os.unlink(part)

    print(f"\n{s.passed} passed, {s.failed} failed")
    return 1 if s.failed else 0


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("image")
    ap.add_argument("--run", nargs="*")
    ap.add_argument("--smp", type=int, default=4)
    ap.add_argument("--timeout", type=int, default=60)
    ap.add_argument("--no-fs", action="store_true")
    ap.add_argument("--no-net", action="store_true")
    args = ap.parse_args()

    work = args.image + ".test"
    shutil.copyfile(args.image, work)
    if args.run is not None:
        vm = VM(work, smp=args.smp, log=sys.stdout)
        try:
            vm.boot(args.timeout)
            for c in args.run:
                vm.cmd(c, args.timeout)
        except (TimeoutError, RuntimeError) as e:
            print(f"\n[test.py] {e}")
        finally:
            vm.close()
        return 0
    return run_suite(work, args.smp)


if __name__ == "__main__":
    sys.exit(main())
