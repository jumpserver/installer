from pathlib import Path
import sys
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
import gateway_drain as drain


class DrainTests(unittest.TestCase):
    ports = {"443/tcp": [{"HostPort": "8443"}], "2222/tcp": [{"HostPort": "22"}]}
    header = "  sl  local_address rem_address   st\n"

    def test_http_only(self):
        for st in ("0A", "06", "07"):
            self.assertTrue(drain.can_shorten(self.ports, self.header +
                            f"0: 00000000:08AE - {st}\n1: 0100007F:01BB - 01"))

    def test_conservative_fallback(self):
        for st in ("01", "02", "03", "08", "09"):
            for addr in ("0"*8, "0"*32):
                self.assertFalse(drain.can_shorten(self.ports, self.header + f"1: {addr}:08AE - {st}"))
        self.assertFalse(drain.can_shorten({}, self.header))
        self.assertFalse(drain.can_shorten(dict(self.ports, **{"53/udp": [{}]}), self.header))
        self.assertFalse(drain.can_shorten(self.ports, ""))
        with patch("gateway_drain.subprocess.check_output", side_effect=OSError):
            self.assertFalse(drain.idle_streams())


if __name__ == "__main__":
    unittest.main()
