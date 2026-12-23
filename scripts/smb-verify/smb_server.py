#!/usr/bin/env python3
"""A real SMB2 server for check-smb-signin.sh, via impacket's SimpleSMBServer.

Serves a fixture directory over SMB2 on a high port with a known user name and
password. Prints the port on the first line, then "ready" once the server is
listening, so the shell wrapper knows when to start the Swift harness.

usage: smb_server.py <port> <share-name> <fixture-root> <username> <password>
"""
import sys
import threading
import time
import socket

from impacket.smbserver import SimpleSMBServer
from impacket.ntlm import compute_lmhash, compute_nthash


def main():
    port = int(sys.argv[1])
    share_name = sys.argv[2]
    fixture_root = sys.argv[3]
    username = sys.argv[4]
    password = sys.argv[5]

    server = SimpleSMBServer(listenAddress="127.0.0.1", listenPort=port)
    server.addShare(share_name.upper(), fixture_root)
    server.setSMB2Support(True)
    # addCredential expects the LM and NT hashes as hex strings or bytes —
    # not the plain-text password. Compute them from the password.
    lmhash = compute_lmhash(password)
    nthash = compute_nthash(password)
    server.addCredential(username, 0, lmhash, nthash)

    print(port, flush=True)

    # start() blocks; run it in a daemon thread and print "ready" once the
    # listening socket is up.
    thread = threading.Thread(target=server.start, daemon=True)
    thread.start()

    # Wait for the server to actually bind.
    for _ in range(50):
        try:
            s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
            s.settimeout(0.5)
            s.connect(("127.0.0.1", port))
            s.close()
            print("ready", flush=True)
            break
        except (socket.error, ConnectionRefusedError):
            time.sleep(0.2)
    else:
        print("failed", flush=True)
        sys.exit(1)

    # Keep the main thread alive.
    try:
        while True:
            time.sleep(1)
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
