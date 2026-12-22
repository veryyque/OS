
import socket
import subprocess
import threading
import time
import unittest
import uuid

from http.server import HTTPServer, BaseHTTPRequestHandler

PROXY = "http://127.0.0.1:80"
MIB = 1024 * 1024
CACHE_LIMIT = 100 * MIB
requests_count = 0

class Handler(BaseHTTPRequestHandler):

    def do_GET(self):
        global requests_count
        requests_count += 1

        if "/large/" in self.path:
            size_mib = int(self.path.split("/")[-2])
            self.send_response(200)
            self.send_header("Content-Length", str(size_mib * MIB))
            self.end_headers()
            block = b"x" * MIB
            try:
                for _ in range(size_mib):
                    self.wfile.write(block)
            except (BrokenPipeError, ConnectionResetError):
                # Прокси может прервать загрузку при достижении лимита.
                pass
            return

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

# Для больших ответов считаем полученные байты без хранения всего тела в Python.
def large_request(url):
    print("TEST URL:", url)

    result = subprocess.run(
        [
            "curl", "-q", "-sS", "--http1.0", "--noproxy", "",
            "--max-time", "60", "-x", PROXY,
            "-o", "/dev/null", "-w", "%{http_code} %{size_download}", url
        ],
        capture_output=True,
        text=True
    )

    status, received = map(int, result.stdout.split())
    print(f"HTTP {status}, received {received / MIB:.2f} MiB, curl exit {result.returncode}")
    return result.returncode, status, received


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


    # 8. Проверка вытеснения самой старой записи (FIFO).
    def test_08_cache_eviction(self):
        first = self.base_url + "/large/40/first"
        second = self.base_url + "/large/40/second"
        third = self.base_url + "/large/40/third"
        expected = (0, 200, 40 * MIB)
        before = requests_count

        self.assertEqual(large_request(first), expected)
        self.assertEqual(large_request(second), expected)
        self.assertEqual(large_request(first), expected)
        self.assertEqual(requests_count - before, 2)
        print("80 MiB: both resources fit in the cache")

        self.assertEqual(large_request(third), expected)
        self.assertEqual(requests_count - before, 3)
        self.assertEqual(large_request(second), expected)
        self.assertEqual(large_request(third), expected)
        self.assertEqual(requests_count - before, 3)
        print("120 MiB requested: second and third are still cached")

        self.assertEqual(large_request(first), expected)
        self.assertEqual(requests_count - before, 4)
        print("Oldest resource was evicted and fetched again")

    # 9. Проверка ресурса больше лимита кэша.
    def test_09_cache_limit(self):
        url = self.base_url + "/large/101/oversized"
        before = requests_count

        for _ in range(2):
            code, status, received = large_request(url)
            self.assertEqual(status, 200)
            self.assertEqual(code, 18)  # curl: тело короче Content-Length
            self.assertGreater(received, 95 * MIB)
            self.assertLess(received, CACHE_LIMIT)

        self.assertEqual(requests_count - before, 2)
        print("100 MiB limit enforced; incomplete response was not cached")


if __name__ == "__main__":
    unittest.main(verbosity=2)
