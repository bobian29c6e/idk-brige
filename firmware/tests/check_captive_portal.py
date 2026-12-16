"""Read-only HTTP checks against a reachable ESP in setup or normal mode.

Run: python3 firmware/tests/check_captive_portal.py <ESP-IP> [--normal]
Does not join Wi-Fi, submit credentials, or change device settings.
"""

import argparse
import http.client
import json


def get(address, path, host=None):
    connection = http.client.HTTPConnection(address, timeout=5)
    try:
        connection.request("GET", path, headers={"Host": host or address})
        response = connection.getresponse()
        body = response.read()
        return response.status, dict(response.getheaders()), body
    finally:
        connection.close()


def check(address, normal, portal_ip):
    status, _, body = get(address, "/api/info")
    assert status == 200, (status, body)
    assert json.loads(body)["provisioning"] == (not normal), body
    status, _, body = get(address, "/")
    assert status == 200 and b"OtakuLink" in body, (status, body)
    if not normal:
        assert b"/api/wifi" in body, body
    probes = (
        ("connectivity.samsung.com.cn", "/generate_204"),
        ("connectivitycheck.gstatic.com", "/generate_204"),
        ("captive.apple.com", "/hotspot-detect.html"),
        ("connectivity.samsung.com.cn", "/"),
    )
    for host, path in probes:
        status, headers, body = get(address, path, host)
        if normal:
            assert status == (200 if path == "/" else 404), (host, path, status)
        else:
            assert status == 302, (host, path, status)
            assert headers.get("Location") == f"http://{portal_ip}/", headers
            assert headers.get("Cache-Control") == "no-store", headers
            assert body, "iOS requires a nonempty redirect body"
        print(f"PASS {host}{path}: {status}")
    print("HTTP checks passed; phone popup still requires a real phone test.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("address")
    parser.add_argument("--normal", action="store_true")
    parser.add_argument("--portal-ip", help="AP IP, if testing via the station interface")
    args = parser.parse_args()
    check(args.address, args.normal, args.portal_ip or args.address)
