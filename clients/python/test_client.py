"""
Unit and integration tests for the Helix Python client.
"""

import socket
import struct
from unittest.mock import Mock
import unittest
from helix_client import HelixClient, crc32c, MAGIC, VERSION, OP_PING, OP_PONG


class TestHelixClient(unittest.TestCase):
    def test_connect_ipv6_loopback(self):
        if not socket.has_ipv6:
            self.skipTest("IPv6 is unavailable")
        with socket.socket(socket.AF_INET6, socket.SOCK_STREAM) as listener:
            try:
                listener.bind(("::1", 0))
            except OSError as exc:
                self.skipTest(f"IPv6 loopback cannot be bound: {exc}")
            listener.settimeout(2)
            listener.listen(1)
            with HelixClient("::1", listener.getsockname()[1], timeout=2) as client:
                peer, _ = listener.accept()
                with peer:
                    self.assertEqual(client.sock.family, socket.AF_INET6)
                    self.assertEqual(client.sock.gettimeout(), 2)
                    self.assertTrue(client.sock.getsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY))
                    self.assertIs(client.connect(), client)
            self.assertIsNone(client.sock)

    def test_response_header_rejects_wrong_version_or_correlation(self):
        for version, correlation in ((2, 1), (1, 2)):
            with self.subTest(version=version, correlation=correlation):
                client = HelixClient()
                sock = Mock(spec=socket.socket)
                client.sock = sock
                sock.recv.return_value = struct.pack(">4sBHQII", MAGIC, version, OP_PONG, correlation, 0, 0)
                with self.assertRaisesRegex(ValueError, "version|correlation"):
                    client.ping()
                self.assertIsNone(client.sock)
                sock.close.assert_called_once()

    def test_bad_frame_or_transport_failure_discards_connection(self):
        for header, body, error in (
            (struct.pack(">4sBHQII", b"BAD!", 1, OP_PONG, 1, 0, 0), b"", ValueError),
            (struct.pack(">4sBHQII", MAGIC, 1, OP_PONG, 1, 3, 0), b"bad", ValueError),
            (b"", b"", ConnectionResetError),
        ):
            with self.subTest(header=header):
                client = HelixClient()
                sock = Mock(spec=socket.socket)
                client.sock = sock
                sock.recv.side_effect = [header, body]
                with self.assertRaises(error):
                    client.ping()
                self.assertIsNone(client.sock)
                sock.close.assert_called_once()
        client = HelixClient()
        sock = Mock(spec=socket.socket)
        client.sock = sock
        sock.sendall.side_effect = TimeoutError("send timed out")
        with self.assertRaises(TimeoutError):
            client.ping()
        self.assertIsNone(client.sock)
        sock.close.assert_called_once()

    def test_matching_response_header_succeeds(self):
        client = HelixClient()
        sock = Mock(spec=socket.socket)
        client.sock = sock
        sock.recv.return_value = struct.pack(">4sBHQII", MAGIC, VERSION, OP_PONG, 1, 0, 0)
        self.assertEqual(client.ping(), {"status": "ok"})
        self.assertIs(client.sock, sock)

    def test_crc32c_castagnoli(self):
        # Known standard test vectors for CRC-32C
        self.assertEqual(crc32c(b"123456789"), 0xE3069283)
        self.assertEqual(crc32c(b""), 0x00000000)
        self.assertIsInstance(crc32c(b"helix-distributed-kernel"), int)

    def test_protocol_constants(self):
        self.assertEqual(MAGIC, b"HLX1")
        self.assertEqual(VERSION, 1)
        self.assertEqual(OP_PING, 0x0001)


if __name__ == "__main__":
    unittest.main()
