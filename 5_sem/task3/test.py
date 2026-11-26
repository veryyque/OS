
import socket
import subprocess
import threading
import time
import unittest
import uuid

from http.server import HTTPServer, BaseHTTPRequestHandler

PROXY = "http://127.0.0.1:80"
requests_count = 0

class Handler(BaseHTTPRequestHandler):

    def do_GET(self):
        global requests_count
        requests_count += 1

        self.send_response(200)
        self.end_headers()

        if "/slow" in self.path:
            for i in range(5):
                self.wfile.write(f"Block {i}\n".encode())
                self.wfile.flush()
                time.sleep(1)
        else:
            self.wfile.write(b"Hello from server")

    def log_message(self, *args):
        pass

#запрос через прокси
def request(url, method="GET", version="1.0"):
    print("TEST URL:", url)

    result = subprocess.run(
        [
            "curl", "-q", "-sS", "-v",
            "--http" + version,
            "--noproxy", "",
            "--max-time", "20",
            "-x", PROXY,
            "-X", method,
            "-w", "\n%{http_code}",
            url
        ],
        capture_output=True,
        text=True,
        check=True
    )

    print(result.stderr)

    body, status = result.stdout.rsplit("\n", 1)
    return int(status), body

class ProxyTests(unittest.TestCase):

    @classmethod
    def setUpClass(cls):
        cls.server = HTTPServer(("127.0.0.1", 0), Handler)

        cls.base_url = (
            f"http://127.0.0.1:{cls.server.server_port}"
            f"/{uuid.uuid4().hex}"
        )

        cls.thread = threading.Thread(
            target=cls.server.serve_forever,
            daemon=True
        )
        cls.thread.start()

    @classmethod
    def tearDownClass(cls):
        cls.server.shutdown()
        cls.server.server_close()
        cls.thread.join()

    # 1. Проверка подключения
    def test_01_connection(self):
        with socket.create_connection(
            ("127.0.0.1", 80), timeout=3
        ):
            pass

    # 2. Проверка GET
    def test_02_get(self):
        status, body = request(self.base_url + "/get")

        self.assertEqual(status, 200)
        self.assertEqual(body, "Hello from server")

    # 3. Проверка кэша
    def test_03_cache(self):
        url = self.base_url + "/cache"
        before = requests_count

        first = request(url)
        second = request(url)

        self.assertEqual(first, (200, "Hello from server"))
        self.assertEqual(first, second)
        self.assertEqual(requests_count - before, 1)

    # 4. Проверка многопоточности
    def test_04_multithreading(self):
        url = self.base_url + "/slow_multi"
        before = requests_count
        results = []

        def client():
            results.append(request(url))

        threads = []

        for i in range(3):
            thread = threading.Thread(target=client)
            threads.append(thread)
            thread.start()

        for thread in threads:
            thread.join()

        expected = "".join(
            f"Block {i}\n" for i in range(5)
        )

        self.assertEqual(len(results), 3)

        for result in results:
            self.assertEqual(result, (200, expected))

        self.assertEqual(requests_count - before, 1)

    # 5. Проверка потоковой передачи
    def test_05_streaming(self):
        url = self.base_url + "/slow_stream"
        start = time.monotonic()

        process = subprocess.Popen(
            [
                "curl", "-sS", "-N",
                "--http1.0",
                "--noproxy", "",
                "--max-time", "15",
                "-x", PROXY, url
            ],
            stdout=subprocess.PIPE,
            text=True
        )

        try:
            first = process.stdout.readline()
            first_time = time.monotonic() - start

            rest, _ = process.communicate(timeout=15)
            total_time = time.monotonic() - start

            print(f"\nFirst block: {first_time:.2f} sec")
            print(f"Total time: {total_time:.2f} sec")

            expected = "".join(
                f"Block {i}\n" for i in range(5)
            )

            self.assertEqual(process.returncode, 0)
            self.assertEqual(first + rest, expected)
            self.assertLess(first_time, 3)
            self.assertGreater(total_time, 4)

        finally:
            if process.poll() is None:
                process.kill()
                process.communicate()

    # 6. Проверка POST
    def test_06_post(self):
        status, body = request(
            self.base_url + "/post", method="POST"
        )

        self.assertEqual(status, 501)

    # 7. Проверка HTTP/1.1
    def test_07_http11(self):
        status, body = request(
            self.base_url + "/version", version="1.1"
        )

        self.assertEqual(status, 400)


if __name__ == "__main__":
    unittest.main(verbosity=2)
