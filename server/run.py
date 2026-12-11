"""Runs the receiver on both listeners in one process, so there is one mover and one pairing code.

localhost:8860 for tailscale serve and the pairing page; LAN_PORT over HTTPS for phones paired by QR code.
"""

import asyncio
import logging

import uvicorn

import server


async def main() -> None:
    server.ROOT.mkdir(parents=True, exist_ok=True)
    server.ensure_cert()
    # Started hidden with no console, so requests and errors go to a file for diagnosing phone problems.
    logging.basicConfig(filename=server.ROOT / "receiver.log", level=logging.INFO, format="%(asctime)s %(message)s")
    # Connections stay open for 2 minutes between requests (uvicorn's default is 5 seconds). The phone reuses them,
    # and a connection closed under it failed with "connection lost" (-1005) and a retry.
    local = uvicorn.Server(uvicorn.Config(server.app, host="127.0.0.1", port=8860, log_config=None, timeout_keep_alive=120))
    lan = uvicorn.Server(uvicorn.Config(
        server.app, host="0.0.0.0", port=server.LAN_PORT, lifespan="off", log_config=None, timeout_keep_alive=120,
        ssl_certfile=str(server.CERT), ssl_keyfile=str(server.CERT_KEY),
    ))
    await asyncio.gather(local.serve(), lan.serve())


if __name__ == "__main__":
    asyncio.run(main())
