"""Start a HERO11 livestream to A CAM's local RTMP server over BLE, and stop it when A CAM lets go.

Run by GoProWiFiClient with the Open GoPro SDK's Python:
    python gopro_livestream.py <ssid> <rtmp url> [lens]   (lens: 0 Wide, 4 Linear, 3 SuperView)
    python gopro_livestream.py --scan     (prints "network: <ssid>" for each network the camera sees)
The Wi-Fi password arrives as the first line of stdin, so it never shows in the process list.
The stream stops on SIGTERM or when stdin closes (A CAM quit or crashed).
Later stdin lines "lens <n>" restart the stream with that lens over the same Bluetooth link.
Each progress line starts with "status: " so A CAM can show it.
"""

import asyncio
import signal
import sys
import threading

from returns.pipeline import is_successful

from open_gopro import WirelessGoPro
from open_gopro.models import proto, streaming
from open_gopro.features import CohnFeature


# Camera-on-Home-Network is HERO12+; a HERO11 never answers its status query, so the SDK
# would sit in "waiting for COHN" on every connect. We stream over RTMP and never need it.
async def _skip_cohn_open(self, *args, **kwargs) -> None:
    self._supported = False


async def _skip_cohn_wait(self) -> None:
    return None


CohnFeature.open = _skip_cohn_open
CohnFeature.wait_until_ready = _skip_cohn_wait


def status(text: str) -> None:
    print(f"status: {text}", flush=True)


async def scan() -> int:
    status("Connecting over Bluetooth")
    async with WirelessGoPro(interfaces={WirelessGoPro.Interface.BLE}) as gopro:
        status("Scanning Wi-Fi")
        result = await gopro.access_point.scan_wifi_networks()
        if not is_successful(result):
            status(f"Scan failed: {result.failure()}")
            return 1
        for entry in result.unwrap().entries:
            print(f"network: {entry.ssid}", flush=True)
    return 0


async def main(ssid: str, url: str, lens: int | None, stop: asyncio.Event) -> int:
    password = sys.stdin.readline().rstrip("\n")
    loop = asyncio.get_running_loop()

    lens_changed = asyncio.Event()
    wanted = {"lens": lens}

    def set_lens(value: int) -> None:
        wanted["lens"] = value
        lens_changed.set()

    def read_commands() -> None:
        for line in sys.stdin:
            parts = line.split()
            if len(parts) == 2 and parts[0] == "lens" and parts[1].isdigit():
                loop.call_soon_threadsafe(set_lens, int(parts[1]))
        loop.call_soon_threadsafe(stop.set)  # stdin closed

    threading.Thread(target=read_commands, daemon=True).start()

    status("Connecting over Bluetooth")
    async with WirelessGoPro(interfaces={WirelessGoPro.Interface.BLE}) as gopro:
        status(f"Joining {ssid}")
        result = await gopro.access_point.connect(ssid, password)
        if not is_successful(result):
            status(f"Wi-Fi failed: {result.failure()}")
            return 1

        while True:
            lens_changed.clear()
            status("Starting stream")
            result = await gopro.streaming.start_stream(
                streaming.StreamType.LIVE,
                streaming.LivestreamOptions(
                    url=url,
                    minimum_bitrate=1000,
                    starting_bitrate=2500,
                    maximum_bitrate=4000,
                    resolution=proto.EnumWindowSize.WINDOW_SIZE_720,
                    encode=False,  # Don't also record to the SD card: saves battery and heat
                    fov=wanted["lens"],
                ),
            )
            if not is_successful(result):
                status(f"Stream failed: {result.failure()}")
                return 1

            status("Streaming")
            stop_wait = asyncio.ensure_future(stop.wait())
            lens_wait = asyncio.ensure_future(lens_changed.wait())
            await asyncio.wait({stop_wait, lens_wait}, return_when=asyncio.FIRST_COMPLETED)
            stop_wait.cancel()
            lens_wait.cancel()
            if stop.is_set():
                break
            # Several quick taps collapse into one restart with the last lens
            await asyncio.sleep(0.5)
            status("Changing lens")
            await gopro.streaming.stop_active_stream()

        status("Stopping stream")
        await gopro.streaming.stop_active_stream()
        await gopro.ble_command.release_network()
    return 0


async def main_with_deadline(ssid: str, url: str, lens: int | None) -> int:
    # A CAM may already be gone when we stop, so nobody would SIGKILL a hung Bluetooth
    # goodbye: give the clean stop 10 seconds after the stop request, then exit anyway.
    stop = asyncio.Event()  # set by a signal, or by main itself when stdin closes
    task = asyncio.ensure_future(main(ssid, url, lens, stop))
    loop = asyncio.get_running_loop()
    for sig in (signal.SIGTERM, signal.SIGINT):
        loop.add_signal_handler(sig, stop.set)
    done, _ = await asyncio.wait({task, asyncio.ensure_future(stop.wait())}, return_when=asyncio.FIRST_COMPLETED)
    if task in done:
        return task.result()
    try:
        return await asyncio.wait_for(task, 10)
    except asyncio.TimeoutError:
        return 1


if __name__ == "__main__":
    if sys.argv[1] == "--scan":
        sys.exit(asyncio.run(scan()))
    sys.exit(asyncio.run(main_with_deadline(sys.argv[1], sys.argv[2], int(sys.argv[3]) if len(sys.argv) > 3 else None)))
