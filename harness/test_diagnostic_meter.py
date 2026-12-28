import unittest
from concurrent.futures import ThreadPoolExecutor

from diagnostic_meter import DiagnosticMeter


class MeterTests(unittest.TestCase):
    def test_isolation(self):
        m = DiagnosticMeter()
        first = m.read()
        first["denials"]["auth"] = 88
        second = m.read()
        self.assertEqual(second["denials"]["auth"], 0)
        self.assertEqual(second["sequence"], 2)
        self.assertEqual(first["generation"], second["generation"])
        self.assertGreaterEqual(second["elapsed_ms"], first["elapsed_ms"])
        self.assertNotEqual(second["generation"], DiagnosticMeter().read()["generation"])
        self.assertFalse(second["independently_verified"])

    def test_closed_vocabulary(self):
        m = DiagnosticMeter()
        for value in (None, {}, "external", 33):
            with self.assertRaises(ValueError):
                m.denied(value)
        self.assertEqual(m.read()["denials"], dict(auth=0, http_policy=0, websocket_policy=0))

    def test_concurrent(self):
        m = DiagnosticMeter()

        def sample(i):
            m.denied(("auth", "http_policy", "websocket_policy")[i % 3])
            return m.read()["sequence"]

        with ThreadPoolExecutor(max_workers=8) as pool:
            self.assertEqual(sorted(pool.map(sample, range(3000))), list(range(1, 3001)))
        self.assertEqual(set(m.read()["denials"].values()), {1000})


if __name__ == "__main__":
    unittest.main()
